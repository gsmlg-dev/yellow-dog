defmodule YellowDog.Management.ForwardZones do
  @moduledoc "Management forwarding zones and their desired Worker assignments."

  import Ecto.Changeset, only: [change: 2]
  import Ecto.Query

  alias YellowDog.ConfigSpec
  alias YellowDog.Management.{Access, Database, DnsViews, ForwardZone, Repo, Service, Worker}
  alias YellowDog.Management.ForwardZone.Assignment

  def list(caller, view_id \\ "fallback") do
    with :ok <- Access.authorize(caller, "config:read"),
         {:ok, view} <- DnsViews.get_resource(view_id) do
      Database.read(fn ->
        zones =
          Repo.all(
            from(zone in view_zones(view_id),
              left_join: assignment in Assignment,
              on: assignment.forward_zone_id == zone.id,
              group_by: zone.id,
              order_by: [zone.name, zone.id],
              select: {
                zone,
                fragment(
                  "array_remove(array_agg(? ORDER BY ?), NULL)",
                  assignment.worker_id,
                  assignment.worker_id
                )
              }
            )
          )
          |> Enum.map(fn {zone, worker_ids} -> %{zone | worker_ids: worker_ids} end)

        workers =
          Repo.all(
            from(w in Worker,
              where: w.id in ^view["worker_ids"],
              order_by: [w.name, w.id],
              select: map(w, [:id, :name])
            )
          )

        %{zones: zones, workers: workers}
      end)
    end
  end

  def create(caller, params), do: write(caller, fn -> create!(params) end)

  @doc false
  def create!(params) do
    true = Repo.in_transaction?()
    {zone, worker_ids} = input!(params, Map.has_key?(params, "view_id"))
    workers = lock_workers!(worker_ids)
    view_id = DnsViews.lock_zone_view!(Map.get(params, "view_id", "fallback"))
    DnsViews.validate_zone_workers!(view_id, worker_ids)
    validate_assignments!(zone, view_id, worker_ids, nil)

    saved =
      Repo.insert!(%ForwardZone{
        name: zone["name"],
        forwarders: zone["forwarders"],
        dns_view_id: view_id
      })

    assign_workers(saved.id, worker_ids)
    bump_workers(workers)
    %{saved | worker_ids: worker_ids}
  end

  def update(caller, id, expected_revision, params) do
    write(caller, fn ->
      saved = lock_zone!(id, expected_revision)
      view_id = DnsViews.zone_view_id(saved.dns_view_id)

      if Map.get(params, "view_id", view_id) != view_id,
        do: abort("invalid_request", "A forwarding zone must remain in its DNS View")

      {zone, worker_ids} = input!(params, true)
      workers = lock_workers!(Enum.uniq(worker_ids ++ assigned_workers(saved.id)))
      DnsViews.validate_zone_workers!(saved.dns_view_id, worker_ids)
      validate_assignments!(zone, saved.dns_view_id, worker_ids, saved.id)

      saved =
        saved
        |> change(
          name: zone["name"],
          forwarders: zone["forwarders"],
          revision: saved.revision + 1
        )
        |> Repo.update!()

      Repo.delete_all(from(a in Assignment, where: a.forward_zone_id == ^saved.id))
      assign_workers(saved.id, worker_ids)
      bump_workers(workers)
      %{saved | worker_ids: worker_ids}
    end)
  end

  def delete(caller, id, expected_revision) do
    write(caller, fn ->
      saved = lock_zone!(id, expected_revision)
      workers = lock_workers!(assigned_workers(saved.id))
      Repo.delete!(saved)
      bump_workers(workers)
      :deleted
    end)
  end

  @doc "Load a Worker's forwarding zones in the canonical WorkerPlan shape."
  def target_zones(worker_id, views \\ nil) do
    views = views || DnsViews.target_views(worker_id)
    view_ids = MapSet.new(views, & &1["id"])

    Repo.all(
      from(assignment in Assignment,
        join: zone in ForwardZone,
        on: zone.id == assignment.forward_zone_id,
        where: assignment.worker_id == ^worker_id,
        order_by: [zone.name, zone.dns_view_id],
        select: %{
          "name" => zone.name,
          "forwarders" => zone.forwarders,
          "view_id" => zone.dns_view_id
        }
      )
    )
    |> Enum.map(&Map.update!(&1, "view_id", fn id -> DnsViews.zone_view_id(id) end))
    |> Enum.filter(&MapSet.member?(view_ids, &1["view_id"]))
  end

  def merge_target_zones(legacy, assigned) do
    assigned_keys = MapSet.new(assigned, &{&1["view_id"], &1["name"]})

    previous =
      legacy
      |> Enum.map(&Map.put(&1, "view_id", DnsViews.zone_view_id(nil)))
      |> Enum.reject(&MapSet.member?(assigned_keys, {&1["view_id"], &1["name"]}))

    previous ++ assigned
  end

  defp write(caller, fun) do
    with :ok <- Access.authorize(caller, "data:write"),
         {:ok, result} <- Database.read(fn -> Repo.transaction(fn -> run_write(fun) end) end) do
      result
    end
  end

  defp run_write(fun) do
    fun.()
  catch
    {:management_abort, error} -> Repo.rollback(error)
  end

  defp input!(%{"name" => name, "forwarders" => forwarders} = params, allow_empty?) do
    if Map.keys(params) -- ~w(name forwarders worker_ids view_id) != [],
      do: abort("invalid_request", "Unknown forwarding zone fields")

    ids = Map.get(params, "worker_ids", [])

    unless is_list(ids) and length(ids) <= 256 and (allow_empty? or ids != []) and
             Enum.all?(ids, &valid_worker_id?/1) and length(Enum.uniq(ids)) == length(ids) do
      abort("invalid_workers", "Select distinct registered Workers")
    end

    [zone] = normalize!([%{"name" => name, "forwarders" => forwarders}])
    {zone, Enum.sort(ids)}
  end

  defp input!(_, _),
    do: abort("invalid_request", "Enter a suffix, upstreams and Worker assignments")

  defp valid_worker_id?(id) when is_binary(id) and byte_size(id) in 1..64,
    do: Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, id)

  defp valid_worker_id?(_), do: false

  defp normalize!(zones) do
    case ConfigSpec.normalize_forward_zones(zones) do
      {:ok, zones} -> zones
      {:error, [%{code: code, message: message} | _]} -> abort(to_string(code), message)
    end
  end

  defp lock_zone!(id, expected_revision) do
    unless match?({:ok, _}, Ecto.UUID.cast(id)),
      do: abort("forward_zone_not_found", "Forwarding zone not found")

    case Repo.one(from(z in ForwardZone, where: z.id == ^id, lock: "FOR UPDATE")) do
      nil ->
        abort("forward_zone_not_found", "Forwarding zone not found")

      %{revision: ^expected_revision} = zone ->
        zone

      _ ->
        abort("revision_conflict", "The forwarding zone changed. Refresh and review it again.")
    end
  end

  # Target preview and publication take the same Worker locks. Writers always lock
  # the entire affected set in ID order before validating or changing assignments.
  defp lock_workers!(ids) do
    workers =
      Repo.all(
        from(w in Worker, where: w.id in ^ids, order_by: w.id, lock: "FOR UPDATE", select: w.id)
      )

    if length(workers) == length(ids),
      do: workers,
      else: abort("worker_not_found", "One or more selected Workers are no longer registered")
  end

  defp validate_assignments!(zone, view_id, worker_ids, previous_zone_id) do
    zone = Map.put(zone, "view_id", DnsViews.zone_view_id(view_id))

    assigned =
      from(assignment in Assignment,
        join: saved in ForwardZone,
        on: saved.id == assignment.forward_zone_id,
        where: assignment.worker_id in ^worker_ids,
        select:
          {assignment.worker_id,
           %{
             "name" => saved.name,
             "forwarders" => saved.forwarders,
             "view_id" => saved.dns_view_id
           }}
      )

    assigned =
      if previous_zone_id do
        where(assigned, [assignment], assignment.forward_zone_id != ^previous_zone_id)
      else
        assigned
      end

    current =
      assigned
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), fn {_worker, zone} ->
        Map.update!(zone, "view_id", &DnsViews.zone_view_id/1)
      end)

    legacy =
      Repo.all(
        from(service in Service,
          where: service.worker_id in ^worker_ids and service.type == "dns",
          select: {service.worker_id, service.config}
        )
      )
      |> Map.new(fn {id, config} -> {id, config["forward_zones"] || []} end)

    Enum.each(worker_ids, fn worker_id ->
      existing = Map.get(current, worker_id, [])

      if Enum.any?(existing, &(&1["view_id"] == zone["view_id"] and &1["name"] == zone["name"])) do
        abort("forward_zone_conflict", "A selected Worker already has this forwarding suffix")
      end

      normalize!(merge_target_zones(Map.get(legacy, worker_id, []), [zone | existing]))
    end)
  end

  defp view_zones("fallback"), do: from(z in ForwardZone, where: is_nil(z.dns_view_id))
  defp view_zones(id), do: from(z in ForwardZone, where: z.dns_view_id == ^id)

  defp assigned_workers(id) do
    Repo.all(from(a in Assignment, where: a.forward_zone_id == ^id, select: a.worker_id))
  end

  defp assign_workers(id, worker_ids) do
    Repo.insert_all(Assignment, Enum.map(worker_ids, &%{forward_zone_id: id, worker_id: &1}))
  end

  defp bump_workers(worker_ids) do
    Repo.update_all(
      from(worker in Worker, where: worker.id in ^worker_ids),
      inc: [revision: 1],
      set: [updated_at: DateTime.utc_now()]
    )
  end

  defp abort(code, message),
    do: throw({:management_abort, %{code: code, message: message, details: %{}}})
end
