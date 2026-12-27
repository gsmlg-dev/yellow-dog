defmodule YellowDog.Management.ZoneSettings do
  @moduledoc "View-scoped zone preferences and Worker membership, independent of record drafts."
  import Ecto.Query

  alias YellowDog.Management.{
    Access,
    Assignment,
    CloudDns,
    DnsViews,
    Repo,
    ResourceVersion,
    Service,
    Worker,
    Zone
  }

  alias YellowDog.Management.CloudDns.{Binding, Provider}

  def get(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Zone{} = zone <- Repo.one(from(z in Zone, where: z.id == ^id and is_nil(z.deleted_at))) do
      {:ok,
       %{
         "id" => id,
         "view_id" => DnsViews.zone_view_id(zone.dns_view_id),
         "revision" => zone.revision,
         "name" => zone.name
       }}
    else
      _ -> {:error, %{code: "not_found", message: "Zone not found"}}
    end
  end

  def default_ttl(id), do: Repo.one!(from(z in Zone, where: z.id == ^id, select: z.default_ttl))

  # The public API catalog is unchanged. Only the authorized UI needs cloud source identities.
  def catalog(caller, rows) do
    ids = Enum.map(rows, & &1["id"])

    settings =
      Repo.all(
        from(z in Zone,
          where: z.id in ^ids,
          select: {z.id, {z.default_ttl, z.cloud_sync_paused}}
        )
      )
      |> Map.new()

    links = visible_sources(sources(ids), Access.ui_admin(caller) == :ok)

    for row <- rows, {ttl, paused} = Map.fetch!(settings, row["id"]) do
      row
      |> Map.put("default_ttl", ttl)
      |> Map.put("cloud_sync_paused", paused)
      |> Map.put("cloud_linked", Map.has_key?(links, row["id"]))
      |> Map.put("sources", Map.get(links, row["id"], []))
    end
  end

  # A data editor can see the sync status, but only an administrator can see the bindings.
  defp visible_sources(links, true), do: links
  defp visible_sources(links, false), do: Map.new(links, fn {id, _} -> {id, []} end)

  defp sources(ids) do
    Repo.all(
      from(b in Binding,
        join: p in Provider,
        on: p.id == b.provider_id,
        where: b.zone_id in ^ids,
        order_by: [b.zone_id, p.name, b.id],
        select: %{
          id: b.id,
          zone_id: b.zone_id,
          name: p.name,
          kind: p.kind,
          remote_id: b.remote_id
        }
      )
    )
    |> Enum.group_by(& &1.zone_id)
  end

  def load(caller, view_id, ids) do
    with :ok <- Access.authorize(caller, "config:read"),
         {:ok, view} <- DnsViews.get_resource(view_id) do
      snapshot = snapshot!(view_id, ids, false)
      admin? = Access.ui_admin(caller) == :ok

      workers =
        Repo.all(
          from(w in Worker,
            join: s in Service,
            on: s.worker_id == w.id and s.type == "dns",
            where: w.id in ^view["worker_ids"],
            order_by: [w.name, w.id],
            select: %{id: w.id, name: w.name, revision: w.revision}
          )
        )

      {:ok,
       Map.merge(snapshot, %{
         workers: workers,
         links: visible_sources(snapshot.links, admin?),
         cloud_admin?: admin?
       })}
    end
  catch
    {:management_abort, error} -> {:error, error}
  end

  defp snapshot!(view_id, ids, lock?) do
    unless is_list(ids) and length(ids) in 1..100 and
             Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))),
           do: abort("invalid_request", "Select up to 100 zones from this page.")

    query = from(z in Zone, where: z.id in ^ids and is_nil(z.deleted_at), order_by: z.id)
    zones = Repo.all(if lock?, do: from(z in query, lock: "FOR UPDATE"), else: query)

    unless length(zones) == length(ids) and
             Enum.all?(zones, &(DnsViews.zone_view_id(&1.dns_view_id) == view_id)),
           do: abort("not_found", "Zone not found in this View.")

    versions =
      Repo.all(
        from(v in ResourceVersion,
          where: v.zone_id in ^ids,
          distinct: v.zone_id,
          order_by: [v.zone_id, desc: v.version],
          select: {v.zone_id, v.id}
        )
      )
      |> Map.new()

    assignments =
      Repo.all(
        from(a in Assignment,
          join: s in Service,
          on: s.id == a.service_id,
          where: a.zone_id in ^ids,
          order_by: a.id,
          select: %{
            id: a.id,
            zone_id: a.zone_id,
            worker_id: s.worker_id,
            version_id: a.resource_version_id,
            updated_at: a.updated_at
          }
        )
      )

    links = sources(ids)

    token =
      {zones, assignments, versions, links}
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    %{
      zones: zones,
      token: token,
      links: links,
      versions: versions,
      assignments: Enum.group_by(assignments, & &1.zone_id)
    }
  end

  # Domain owns the transaction, audit receipt, version confirmation and final plan validation.
  def save!(caller, params, confirm_version) do
    snapshot = snapshot!(params["view_id"], params["zone_ids"], true)

    if snapshot.token != params["expected_token"],
      do:
        abort(
          "revision_conflict",
          "Zone settings, records or assignments changed. Reload before saving."
        )

    mode = params["mode"]
    ids = params["worker_ids"]

    unless mode in ~w(add remove replace) and is_list(ids) and length(ids) <= 256 and
             Enum.all?(ids, &is_binary/1) and Enum.uniq(ids) == ids and
             (mode == "replace" or ids != []),
           do: abort("invalid_request", "Choose an action and up to 256 distinct Workers.")

    changes = Enum.map(snapshot.zones, &changes(&1, snapshot.assignments, ids, mode))
    affected = changes |> Enum.flat_map(&(&1.add ++ &1.remove)) |> Enum.uniq()
    workers = lock_workers!(affected, params["expected_worker_revisions"])
    services = dns_services!(Enum.uniq(ids ++ affected))
    DnsViews.validate_zone_workers!(hd(snapshot.zones).dns_view_id, ids)
    preferences!(caller, snapshot, params["settings"])

    for change <- changes do
      update_membership!(change, services, snapshot.versions, confirm_version)
    end

    workers
  end

  defp changes(zone, assignments, ids, mode) do
    rows = Map.get(assignments, zone.id, [])
    current = Enum.map(rows, & &1.worker_id)
    add = if mode == "remove", do: [], else: ids -- current

    remove =
      case mode do
        "add" -> []
        "remove" -> Enum.filter(current, &(&1 in ids))
        "replace" -> current -- ids
      end

    if length(rows) > 256 or length(current) - length(remove) + length(add) > 256,
      do: abort("assignment_limit", "A zone can have at most 256 Worker assignments.")

    %{zone: zone, add: add, remove: remove}
  end

  defp lock_workers!(ids, revisions) do
    workers = Repo.all(from(w in Worker, where: w.id in ^ids, order_by: w.id, lock: "FOR UPDATE"))

    unless is_map(revisions) and length(workers) == length(ids) and
             Enum.all?(workers, &(revisions[&1.id] == &1.revision)),
           do: abort("revision_conflict", "Worker revision changed. Reload before saving.")

    workers
  end

  defp dns_services!(ids) do
    services =
      Repo.all(
        from(s in Service,
          where: s.worker_id in ^ids and s.type == "dns",
          select: {s.worker_id, s.id}
        )
      )
      |> Map.new()

    if map_size(services) != length(ids),
      do: abort("invalid_workers", "Select Workers with a configured DNS service.")

    services
  end

  defp update_membership!(
         %{zone: zone, add: add, remove: remove},
         services,
         versions,
         confirm_version
       ) do
    if remove != [] do
      removed_ids = Enum.map(remove, &Map.fetch!(services, &1))

      Repo.delete_all(
        from(a in Assignment, where: a.zone_id == ^zone.id and a.service_id in ^removed_ids)
      )
    end

    if add != [] do
      version_id = versions[zone.id] || confirm_version.(zone).id

      for worker_id <- add do
        Repo.insert!(%Assignment{
          zone_id: zone.id,
          service_id: Map.fetch!(services, worker_id),
          resource_version_id: version_id
        })
      end
    end
  end

  defp preferences!(_caller, _snapshot, nil), do: :ok

  defp preferences!(
         caller,
         %{zones: [zone], links: links},
         %{"default_ttl" => ttl, "cloud_sync" => enabled} = settings
       )
       when is_integer(ttl) and ttl in 0..2_147_483_647 and is_boolean(enabled) do
    bound? = Map.has_key?(links, zone.id)

    if enabled != (bound? and not zone.cloud_sync_paused) and Access.ui_admin(caller) != :ok,
      do: abort("forbidden", "Cloud sync settings require administrator access.")

    zone
    |> Ecto.Changeset.change(default_ttl: ttl, cloud_sync_paused: bound? and not enabled)
    |> Repo.update!()

    if enabled and not bound? do
      attrs = %{
        "zone_id" => zone.id,
        "view_id" => DnsViews.zone_view_id(zone.dns_view_id),
        "mode" => "import",
        "provider_id" => settings["provider_id"],
        "remote_id" => settings["remote_id"]
      }

      case CloudDns.add(caller, attrs) do
        {:ok, _} ->
          :ok

        {:error, _} ->
          abort("invalid_binding", "Choose an available cloud zone with the same name.")
      end
    end
  end

  defp preferences!(_, _, _),
    do: abort("invalid_request", "Default TTL must be an integer from 0 to 2147483647 seconds.")

  defp abort(code, message),
    do: throw({:management_abort, %{code: code, message: message, details: %{}}})
end
