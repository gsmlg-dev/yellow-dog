defmodule YellowDog.Management.DnsViewDeletion do
  @moduledoc false
  import Ecto.Query

  alias YellowDog.Management.{Access, Assignment, ForwardZone, Repo, Zone}
  alias YellowDog.Management.CloudDns.Binding

  # The caller holds the Worker and parent View locks. Take the same snapshot
  # on both clicks, including children that can change without bumping the View.
  def preview!(view, caller) do
    impact(view, children!(view.id, caller))
  end

  def delete!(view, caller, token) do
    children = children!(view.id, caller)

    case {impact(view, children), token} do
      {nil, nil} ->
        :ok

      {%{"token" => ^token}, _} ->
        remove_children!(children)

      {preview, nil} ->
        abort("conflict", "Review the resources in this DNS View before deleting it.", %{
          "deletion" => preview
        })

      _ ->
        abort("revision_conflict", "The resources in this DNS View changed. Review them again.")
    end

    Repo.delete!(view)
  end

  defp authorize_bindings!([], _caller), do: :ok
  defp authorize_bindings!(_bindings, nil), do: :ok

  defp authorize_bindings!(_bindings, caller) do
    case Access.ui_admin(caller) do
      :ok -> :ok
      {:error, error} -> throw({:management_abort, error})
    end
  end

  defp children!(id, caller) do
    # Edits may already hold a child lock while waiting for a Worker. Fail
    # closed rather than deadlocking or silently skipping a busy child.
    zones =
      Repo.all(
        from(z in Zone,
          where: z.dns_view_id == ^id and is_nil(z.deleted_at),
          order_by: [z.name, z.id],
          select: map(z, [:id, :name, :revision]),
          lock: "FOR UPDATE NOWAIT"
        )
      )

    forwards =
      Repo.all(
        from(f in ForwardZone,
          where: f.dns_view_id == ^id,
          order_by: [f.name, f.id],
          select: map(f, [:id, :name, :revision]),
          lock: "FOR UPDATE NOWAIT"
        )
      )

    zone_ids = Enum.map(zones, & &1.id)
    forward_ids = Enum.map(forwards, & &1.id)

    # A soft-deleted draft can still own a sync link. Review that link without
    # deleting the draft again or changing its historical revision.
    all_zone_ids = from(z in Zone, where: z.dns_view_id == ^id, select: z.id)

    bindings =
      Repo.all(
        from(b in Binding,
          where: b.dns_view_id == ^id or b.zone_id in subquery(all_zone_ids),
          order_by: b.id,
          select: map(b, [:id, :zone_id, :updated_at]),
          lock: "FOR UPDATE NOWAIT"
        )
      )

    authorize_bindings!(bindings, caller)

    assignments =
      Repo.all(
        from(a in Assignment,
          where: a.zone_id in ^zone_ids,
          order_by: a.id,
          select: {a.id, a.service_id, a.resource_version_id, a.updated_at}
        )
      )

    forwarding =
      Repo.all(
        from(a in ForwardZone.Assignment,
          where: a.forward_zone_id in ^forward_ids,
          order_by: [a.forward_zone_id, a.worker_id],
          select: {a.forward_zone_id, a.worker_id}
        )
      )

    %{
      zones: zones,
      forwards: forwards,
      bindings: bindings,
      assignments: assignments,
      forwarding: forwarding
    }
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :lock_not_available,
        do: abort("revision_conflict", "DNS View resources are being edited. Review them again."),
        else: reraise(error, __STACKTRACE__)
  end

  defp impact(_view, %{zones: [], forwards: [], bindings: []}), do: nil

  defp impact(view, children) do
    snapshot = :erlang.term_to_binary({view.id, view.revision, children}, [:deterministic])
    pending = Enum.count(children.bindings, &is_nil(&1.zone_id))

    %{
      "token" => Base.encode16(:crypto.hash(:sha256, snapshot), case: :lower),
      "zones" => Enum.map(children.zones, & &1.name),
      "forward_zones" => Enum.map(children.forwards, & &1.name),
      "cloud_bindings" => length(children.bindings) - pending,
      "pending_imports" => pending,
      "assignments" => length(children.assignments) + length(children.forwarding)
    }
  end

  defp remove_children!(children) do
    zone_ids = Enum.map(children.zones, & &1.id)
    forward_ids = Enum.map(children.forwards, & &1.id)
    binding_ids = Enum.map(children.bindings, & &1.id)
    now = DateTime.utc_now()

    Repo.delete_all(from(b in Binding, where: b.id in ^binding_ids))
    Repo.delete_all(from(a in Assignment, where: a.zone_id in ^zone_ids))
    Repo.delete_all(from(f in ForwardZone, where: f.id in ^forward_ids))

    # Preserve immutable versions and historical targets. Mark drafts deleted
    # before the parent FK clears their scope, so none enter the fallback View.
    Repo.update_all(from(z in Zone, where: z.id in ^zone_ids),
      set: [deleted_at: now, updated_at: now],
      inc: [revision: 1]
    )
  end

  defp abort(code, message, details \\ %{}),
    do: throw({:management_abort, %{code: code, message: message, details: details}})
end
