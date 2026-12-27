defmodule YellowDog.Management.FlowPolicies do
  @moduledoc """
  Manually reviewed, time-limited responses to current Worker observations.
  The SQL rows express intent. Only an authenticated Worker acknowledgement
  can report application or successful withdrawal.
  """
  use Ecto.Schema
  import Ecto.Query
  alias YellowDog.ConfigSpec.FlowPolicy

  alias YellowDog.Management.{
    Access,
    Audit,
    Caller,
    Database,
    Domain,
    FlowAudit,
    Repo,
    Worker,
    WorkerConnections
  }

  alias YellowDog.ManagementUI.{Endpoint, PubSub}

  @primary_key {:id, :binary_id, autogenerate: true}
  @salt "flow-policy-review-v1"
  @fields ~w(id worker_id revision kind target issued_at_ms expires_at_ms revoked_at_ms status)a

  schema "management_flow_policies" do
    field(:worker_id, :string)
    field(:revision, :integer)
    field(:kind, :string)
    field(:target, :string, redact: true)
    field(:issued_at_ms, :integer)
    field(:expires_at_ms, :integer)
    field(:revoked_at_ms, :integer)
    field(:status, :string, default: "pending")
  end

  def allowed?(caller) do
    Access.ui_admin(caller) == :ok and
      Enum.all?(
        ~w(config:read audit:read targets:publish),
        &(Access.authorize(caller, &1) == :ok)
      )
  end

  def list(caller, id) do
    if allowed?(caller) do
      rows =
        from(p in __MODULE__,
          where: p.worker_id == ^id,
          order_by: [asc: fragment("? = 'removed'", p.status), desc: p.issued_at_ms],
          limit: 48
        )
        |> Repo.all(log: false)

      if rows == [] do
        []
      else
        revision =
          case Domain.get_target(id) do
            {:ok, target} -> target["revision"]
            _ -> nil
          end

        time = now()

        Enum.map(rows, fn p ->
          status =
            cond do
              p.status == "removed" and not is_nil(p.revoked_at_ms) -> "revoked"
              p.status == "removed" -> "expired"
              retired?(p, revision, time) -> "removing"
              true -> p.status
            end

          Map.put(Map.take(p, @fields), :status, status)
        end)
      end
    else
      []
    end
  end

  def preview(caller, id, kind, target, minutes) when minutes in [5, 15, 60] do
    with :ok <- authorize(caller),
         {:ok, result} <- Database.read(fn -> candidate(caller, id, kind, target) end),
         {:ok, revision} <- result do
      time = now()

      p = %{
        id: Ecto.UUID.generate(),
        worker_id: id,
        kind: kind,
        target: target,
        revision: revision,
        issued_at_ms: time,
        expires_at_ms: time + minutes * 60_000,
        revoked_at_ms: nil,
        status: "pending"
      }

      proof = Phoenix.Token.sign(Endpoint, @salt, {Caller.actor(caller), p})
      {:ok, Map.put(p, :proof, proof)}
    end
  end

  def preview(_, _, _, _, _), do: {:error, :invalid}

  def confirm(caller, id, %{worker_id: id, proof: proof} = review) do
    with :ok <- authorize(caller),
         p = Map.delete(review, :proof),
         actor = Caller.actor(caller),
         {:ok, {^actor, ^p}} <- Phoenix.Token.verify(Endpoint, @salt, proof, max_age: 60) do
      change(caller, id, fn ->
        revision = p.revision

        unless (now() - p.issued_at_ms) in 0..60_000 and
                 candidate(caller, id, p.kind, p.target) == {:ok, revision},
               do: Repo.rollback(:stale)

        rows = outstanding(id)

        if Enum.any?(rows, &(&1.target == p.target)) or Repo.get(__MODULE__, p.id, log: false),
          do: Repo.rollback(:duplicate)

        if length(rows) >= FlowPolicy.limit(), do: Repo.rollback(:capacity)
        Repo.insert!(struct!(__MODULE__, p), log: false)
        audit(caller, "confirm_flow_policy", p)
      end)
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :stale}
    end
  end

  def confirm(_, _, _), do: {:error, :invalid}

  def revoke(caller, id, policy_id) do
    with :ok <- authorize(caller),
         {:ok, uuid} <- Ecto.UUID.cast(policy_id) do
      change(caller, id, fn ->
        p = Repo.get_by(__MODULE__, [id: uuid, worker_id: id], log: false)

        if is_nil(p) or p.status == "removed" or not is_nil(p.revoked_at_ms),
          do: Repo.rollback(:stale)

        p |> Ecto.Changeset.change(revoked_at_ms: now()) |> Repo.update!(log: false)
        audit(caller, "revoke_flow_policy", p)
      end)
    else
      :error -> {:error, :invalid}
      error -> error
    end
  end

  defp authorize(caller), do: if(allowed?(caller), do: :ok, else: {:error, :forbidden})

  defp candidate(caller, id, kind, target) do
    with {:ok, worker} <- Domain.get_worker(id),
         %FlowAudit{version: 2, revision: rev} = sample <- FlowAudit.snapshot(caller, worker),
         {:ok, %{"revision" => ^rev, "plan" => plan}} <- Domain.get_target(id) do
      cond do
        not FlowPolicy.permitted?(plan, kind, target) ->
          {:error, :disabled}

        kind == "dns" and not dns_running?(worker, plan) ->
          {:error, :disabled}

        kind == "dns" and Enum.any?(sample.rows, &(target in &1["domains"])) ->
          {:ok, rev}

        kind == "alias" and Enum.any?(sample.rows ++ sample.alerts, &(&1["peer"] == target)) ->
          {:ok, rev}

        true ->
          {:error, :invalid}
      end
    else
      _ -> {:error, :stale}
    end
  end

  defp dns_running?(worker, plan) do
    Enum.any?(plan["services"], fn service ->
      service["type"] == "dns" and
        get_in(worker, ["reported_services", service["id"], "state"]) == "running"
    end)
  end

  defp change(caller, id, action) do
    case Repo.transaction(
           fn ->
             lock!(id)
             unless allowed?(caller), do: Repo.rollback(:forbidden)
             action.()
           end,
           log: false
         ) do
      {:ok, _} ->
        Phoenix.PubSub.broadcast(PubSub, topic(id), {:flow_policies_changed, id})
        :ok

      error ->
        error
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp lock!(id) do
    if is_nil(
         Repo.one(from(w in Worker, where: w.id == ^id, select: w.id, lock: "FOR NO KEY UPDATE"),
           log: false
         )
       ),
       do: Repo.rollback(:stale)
  end

  # Keep the target out of permanent operator logs and backup manifests.
  defp audit(caller, op, p) do
    Repo.insert!(
      %Audit{
        actor: Caller.actor(caller),
        operation: op,
        request: %{
          "worker_id" => p.worker_id,
          "id" => p.id,
          "revision" => p.revision,
          "kind" => p.kind
        },
        result: %{"id" => p.id, "expires_at_ms" => p.expires_at_ms},
        context: Caller.audit_context(caller)
      },
      log: false
    )
  end

  def topic(id), do: "flow_policies:" <> id

  defp outstanding(id) do
    Repo.all(
      from(p in __MODULE__, where: p.worker_id == ^id and p.status != "removed", order_by: p.id),
      log: false
    )
  end

  defp retired?(p, rev, time),
    do: p.revision != rev or p.expires_at_ms <= time or not is_nil(p.revoked_at_ms)

  def enabled?(%{"services" => services}) do
    Enum.any?(services, fn s ->
      s["type"] == "flow_audit" and s["desired_state"] == "running" and
        s["config"]["response_mode"] in ~w(dns alias both)
    end)
  end

  @doc "Build a full desired set and retain its acknowledgement scope in the channel."
  def dispatch(id, token) do
    with {:ok, worker} <- WorkerConnections.authenticated_connection(id, token),
         %{"applied_revision" => applied, "connection_status" => "connected"}
         when is_integer(applied) <- worker,
         {:ok, %{"revision" => rev, "plan" => plan}} <- Domain.get_target(id) do
      rows = outstanding(id)
      time = now()
      {removed, live} = Enum.split_with(rows, &retired?(&1, rev, time))
      # A failed target must not strand a previous revision's rules. Send
      # only withdrawal to the revision the Worker is actually running.
      healthy = applied == rev and is_nil(worker["apply_error"])
      {active, skipped} = if healthy, do: {live, []}, else: {[], live}

      if (healthy and enabled?(plan)) or rows != [] do
        entries =
          for p <- active do
            %{
              "id" => p.id,
              "kind" => p.kind,
              "target" => p.target,
              "expires_at_ms" => p.expires_at_ms
            }
          end

        nonce = Ecto.UUID.generate()

        wire = %{
          "worker_id" => id,
          "revision" => applied,
          "nonce" => nonce,
          "rules" => entries,
          "issued_at_ms" => time
        }

        scope = %{
          revision: rev,
          applied: applied,
          nonce: nonce,
          active: Map.new(active, &{&1.id, &1.kind}),
          skipped: Enum.map(skipped, & &1.id),
          removing: Map.new(removed, &{&1.id, &1.kind})
        }

        {:ok, wire, scope}
      else
        :idle
      end
    else
      :unauthorized -> :unauthorized
      _ -> :idle
    end
  end

  def acknowledge(
        id,
        token,
        %{nonce: nonce} = scope,
        %{"nonce" => nonce, "states" => states, "clean" => clean} = msg
      )
      when map_size(msg) == 3 and is_boolean(clean) and is_map(states) do
    if map_size(states) == map_size(scope.active) and
         Enum.all?(states, fn {key, status} ->
           case scope.active[key] do
             "dns" -> status in ["applied", "failed"]
             "alias" -> status in ["pending", "applied", "preexisting", "failed"]
             _ -> false
           end
         end) do
      Repo.transaction(
        fn ->
          lock!(id)
          revision = scope.revision
          applied = scope.applied

          with {:ok,
                %{"applied_revision" => ^applied, "connection_status" => "connected"} = worker} <-
                 WorkerConnections.authenticated_connection(id, token),
               true <- map_size(scope.active) == 0 or is_nil(worker["apply_error"]),
               {:ok, %{"revision" => ^revision}} <- Domain.get_target(id) do
            time = now()

            Enum.each(outstanding(id), fn p ->
              next =
                cond do
                  scope.removing[p.id] == "dns" or (clean and scope.removing[p.id] == "alias") ->
                    "removed"

                  p.id in scope.skipped ->
                    "failed"

                  not retired?(p, revision, time) ->
                    states[p.id]

                  true ->
                    nil
                end

              if next && next != p.status,
                do: p |> Ecto.Changeset.change(status: next) |> Repo.update!(log: false)
            end)
          else
            :unauthorized -> Repo.rollback(:unauthorized)
            _ -> Repo.rollback(:stale)
          end
        end,
        log: false
      )
    else
      {:error, :invalid}
    end
  end

  def acknowledge(_, _, _, _), do: {:error, :invalid}

  def prune do
    cutoff = now() - 86_400_000

    Repo.delete_all(
      from(p in __MODULE__, where: p.status == "removed" and p.expires_at_ms < ^cutoff),
      log: false
    )
  end

  defp now, do: System.system_time(:millisecond)
end
