defmodule YellowDog.Management.WorkerConnections do
  @moduledoc "Worker enrollment credentials and authenticated runtime observations."
  import Ecto.Query
  require Logger
  alias YellowDog.ConfigSpec
  alias YellowDog.Management.{Audit, Database, Domain, EnrollmentSettings, Repo, Worker}

  @report_keys ~w(worker_id capabilities services applied_revision applied_digest apply_error)
  @id ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/
  @digest ~r/^[a-f0-9]{64}$/
  @errors ~w(dhcp_requires_tls request_failed invalid_response invalid_target apply_failed stale_target identity_mismatch digest_mismatch connection_failed invalid_dns_certificate dns_certificate_storage_failed dns_certificate_reload_failed)

  def create(name, caller \\ nil) do
    if is_binary(name) && byte_size(name) in 1..128 && String.valid?(name) &&
         String.trim(name) == name && not String.contains?(name, <<0>>) do
      enroll(name, caller)
    else
      {:error, error("invalid_request", "Name must be a bounded nonempty string")}
    end
  end

  defp enroll(name, caller) do
    token = new_token()
    worker_id = Ecto.UUID.generate()

    Database.credential(
      fn ->
        case Repo.transaction(fn ->
               case Domain.mutate(
                      "create_worker",
                      %{
                        "id" => worker_id,
                        "name" => name,
                        "expected_capabilities" => ["dns"]
                      },
                      credential_actor(caller),
                      Ecto.UUID.generate(),
                      credential_context(caller)
                    ) do
                 {:ok, worker} ->
                   Repo.get!(Worker, worker["id"])
                   |> Ecto.Changeset.change(connection_token_hash: hash(token))
                   |> Repo.update!()

                   worker

                 {:error, error} ->
                   Repo.rollback(error)
               end
             end) do
          {:ok, worker} -> {:ok, %{"worker" => worker, "token" => token}}
          {:error, error} -> {:error, error}
        end
      end,
      worker_id
    )
  end

  def rotate(worker_id, caller \\ nil) do
    token = new_token()

    Database.credential(
      fn ->
        case Repo.transaction(fn ->
               worker = locked_worker(worker_id)

               case credential_authorize(caller) do
                 :ok -> :ok
                 {:error, failure} -> Repo.rollback(failure)
               end

               if is_nil(worker), do: Repo.rollback(error("not_found", "Worker not found"))

               worker
               |> Ecto.Changeset.change(connection_token_hash: hash(token), last_seen_at: nil)
               |> Repo.update!()

               Repo.insert!(%Audit{
                 actor: credential_actor(caller),
                 operation: "rotate_worker_token",
                 request: %{"worker_id" => worker_id},
                 result: %{"worker_id" => worker_id},
                 context:
                   if(caller, do: YellowDog.Management.Caller.audit_context(caller), else: %{})
               })

               {:ok, result} = Domain.get_worker(worker_id)
               result
             end) do
          {:ok, worker} ->
            YellowDog.Management.FlowAudit.forget(worker_id)
            disconnect(worker_id)
            {:ok, %{"worker" => worker, "token" => token}}

          {:error, error} ->
            {:error, error}
        end
      end,
      worker_id
    )
  end

  # Close live Worker sockets that authenticated with the revoked credential. The
  # rotation is committed; a failed notice must not lose the new token. Joined
  # channels still re-verify before every report and target push.
  defp disconnect(worker_id) do
    YellowDog.ManagementUI.Endpoint.broadcast("worker_socket:" <> worker_id, "disconnect", %{})
  rescue
    error ->
      Logger.error("Worker socket disconnect failed: #{inspect(error.__struct__)}")
      :error
  end

  defp credential_actor(nil), do: "operator"
  defp credential_actor(caller), do: YellowDog.Management.Caller.actor(caller)
  defp credential_context(nil), do: []
  defp credential_context(caller), do: [caller: caller, scope: "ui:admin"]
  defp credential_authorize(nil), do: :ok
  defp credential_authorize(caller), do: YellowDog.Management.Access.ui_admin(caller)

  def bootstrap(worker, token, management_url) do
    "worker_id = #{Jason.encode!(worker["id"])}\ndata_dir = \"data\"\n" <>
      "management_url = #{Jason.encode!(management_url)}\n" <>
      "token = #{Jason.encode!(token)}\n"
  end

  @doc "Notify connected Worker channels that a newer target was confirmed."
  def broadcast_target(worker_id) when is_binary(worker_id),
    do:
      Phoenix.PubSub.broadcast(
        YellowDog.ManagementUI.PubSub,
        "worker_target:" <> worker_id,
        {:worker_target, worker_id}
      )

  def connection_fields(worker) do
    status =
      cond do
        is_nil(worker.last_seen_at) -> "not_yet_connected"
        DateTime.diff(DateTime.utc_now(), worker.last_seen_at, :second) < 45 -> "connected"
        true -> "offline"
      end

    %{
      "connection_status" => status,
      "last_seen_at" => if(worker.last_seen_at, do: DateTime.to_iso8601(worker.last_seen_at)),
      "reported_capabilities" => worker.reported_capabilities,
      "reported_services" => worker.reported_services,
      "applied_revision" => worker.applied_revision,
      "applied_digest" => worker.applied_digest,
      "apply_error" => worker.apply_error
    }
  end

  def connect(token, report) when is_binary(token) and is_map(report) do
    Repo.transaction(fn ->
      worker = locked_worker(report["worker_id"]) || initialize_worker(token, report)

      unless worker && is_binary(worker.connection_token_hash) &&
               Plug.Crypto.secure_compare(worker.connection_token_hash, hash(token)),
             do: Repo.rollback(error("unauthorized", "Invalid Worker credential"))

      unless valid_report?(report) && valid_applied?(worker.id, report),
        do: Repo.rollback(error("invalid_report", "Invalid Worker runtime report"))

      worker
      |> Ecto.Changeset.change(
        last_seen_at: DateTime.utc_now(),
        reported_capabilities: report["capabilities"],
        reported_services: report["services"],
        applied_revision: report["applied_revision"],
        applied_digest: report["applied_digest"],
        apply_error: report["apply_error"]
      )
      |> Repo.update!()

      target =
        case Domain.get_target(worker.id) do
          {:ok, target} -> Map.take(target, ~w(revision digest plan))
          {:error, _} -> nil
        end

      %{"worker_id" => worker.id, "target" => target}
    end)
  end

  def connect(_, _), do: {:error, error("unauthorized", "Invalid Worker credential")}

  @doc "Whether `token` is the Worker's current credential."
  def authorized?(worker_id, token), do: match?({:ok, _}, authenticated_worker(worker_id, token))

  @doc "Read current report fields only after rechecking the Worker credential."
  def authenticated_connection(worker_id, token) do
    with {:ok, worker} <- authenticated_worker(worker_id, token),
         do: {:ok, connection_fields(worker)}
  end

  defp authenticated_worker(worker_id, token) when is_binary(worker_id) and is_binary(token) do
    with %Worker{connection_token_hash: stored} = worker when is_binary(stored) <-
           Repo.get(Worker, worker_id),
         true <- Plug.Crypto.secure_compare(stored, hash(token)) do
      {:ok, worker}
    else
      _ -> :unauthorized
    end
  end

  defp authenticated_worker(_, _), do: :unauthorized

  defp initialize_worker(token, report) do
    unless valid_initial_report?(report) && valid_initial_token?(token),
      do: Repo.rollback(error("unauthorized", "Invalid Worker credential"))

    settings = EnrollmentSettings.lock()
    id = report["worker_id"]

    case locked_worker(id) do
      %Worker{} = worker ->
        worker

      nil ->
        unless settings.allow_anonymous,
          do: Repo.rollback(error("unauthorized", "Invalid Worker credential"))

        case Domain.mutate(
               "create_worker",
               %{"id" => id, "name" => "Worker #{id}", "expected_capabilities" => ["dns"]},
               "anonymous_worker",
               "anonymous_worker:#{id}"
             ) do
          {:ok, _} ->
            Repo.get!(Worker, id)
            |> Ecto.Changeset.change(connection_token_hash: hash(token))
            |> Repo.update!()

          {:error, error} ->
            Repo.rollback(error)
        end
    end
  end

  defp valid_initial_report?(report) do
    id = report["worker_id"]

    # Enrollment has no applied plan. Service capabilities become valid only
    # after a credentialed Worker confirms a published revision and digest.
    valid_report?(report) && report["capabilities"] == ConfigSpec.capabilities(nil) &&
      is_binary(id) && match?({:ok, ^id}, Ecto.UUID.cast(id)) &&
      report["services"] == %{} && is_nil(report["applied_revision"]) &&
      is_nil(report["applied_digest"]) && is_nil(report["apply_error"])
  end

  defp valid_initial_token?(token) when byte_size(token) == 43 do
    case Base.url_decode64(token, padding: false) do
      {:ok, bytes} when byte_size(bytes) == 32 ->
        Base.url_encode64(bytes, padding: false) == token

      _ ->
        false
    end
  end

  defp valid_initial_token?(_), do: false

  defp valid_report?(report) do
    Map.keys(report) -- @report_keys == [] &&
      Enum.all?(@report_keys, &Map.has_key?(report, &1)) &&
      is_list(report["capabilities"]) &&
      valid_services?(report["services"]) &&
      report["apply_error"] in [nil | @errors]
  end

  defp valid_services?(services) when is_map(services) and map_size(services) <= 64 do
    Enum.all?(services, fn {id, observation} ->
      is_binary(id) && Regex.match?(@id, id) && valid_service_observation?(observation)
    end)
  end

  defp valid_services?(_), do: false

  defp valid_service_observation?(%{"state" => state} = observation)
       when map_size(observation) == 1,
       do: state in ~w(running stopped error)

  defp valid_service_observation?(%{"state" => state, "protocols" => protocols} = observation)
       when map_size(observation) == 2 and is_map(protocols) and map_size(protocols) in 1..5 do
    state in ~w(running stopped error partial) and
      Enum.all?(protocols, fn {name, listener} ->
        name in ~w(udp tcp dot doq doh) and valid_listener_observation?(listener)
      end)
  end

  defp valid_service_observation?(%{"state" => "running", "dhcp" => counters} = observation)
       when map_size(observation) == 2,
       do: ConfigSpec.DhcpReport.valid_counters?(counters)

  defp valid_service_observation?(%{"state" => "error", "dhcp_error" => code} = observation)
       when map_size(observation) == 2,
       do: ConfigSpec.DhcpReport.valid_error?(code)

  defp valid_service_observation?(_), do: false

  defp valid_listener_observation?(
         %{"state" => state, "port" => port, "addresses" => addresses} = listener
       )
       when is_integer(port) and port in 1..65_535 and is_list(addresses) and
              length(addresses) in 1..32 do
    Enum.all?(addresses, &ip_address?/1) and valid_listener_certificate?(listener) and
      valid_listener_state?(state, Map.drop(listener, ~w(certificate_revision certificate_error)))
  end

  defp valid_listener_observation?(_), do: false

  defp valid_listener_certificate?(listener) do
    revision = listener["certificate_revision"]

    (is_nil(revision) or (is_integer(revision) and revision in 1..2_147_483_647)) and
      listener["certificate_error"] in [
        nil,
        "invalid_dns_certificate",
        "dns_certificate_reload_failed"
      ]
  end

  defp valid_listener_state?(state, observation) when state in ~w(running stopped),
    do: map_size(observation) == 3

  defp valid_listener_state?(
         "error",
         %{"failure" => %{"address" => address, "reason" => reason} = failure} = observation
       ) do
    map_size(observation) == 4 and map_size(failure) == 2 and address in observation["addresses"] and
      reason in ~w(eaddrinuse eaddrnotavail eacces dns_certificate_not_found invalid_dns_certificate dns_certificate_storage_failed udp_not_ready listener_unavailable listener_failed)
  end

  defp valid_listener_state?(_state, _observation), do: false

  defp ip_address?(address) when is_binary(address) and byte_size(address) <= 45,
    do: match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(address)))

  defp ip_address?(_), do: false

  defp valid_applied?(id, report) do
    case {report["applied_revision"], report["applied_digest"]} do
      {nil, nil} ->
        report["capabilities"] == ConfigSpec.capabilities(nil) and
          valid_dhcp?(report["services"], [])

      {revision, digest}
      when is_integer(revision) and revision in 1..2_147_483_647 and is_binary(digest) ->
        Regex.match?(@digest, digest) &&
          case Domain.get_target(id, revision) do
            {:ok, %{"digest" => ^digest, "plan" => plan}} ->
              report["capabilities"] == ConfigSpec.capabilities(plan) and
                valid_dhcp?(report["services"], plan["services"])

            _ ->
              false
          end

      _ ->
        false
    end
  end

  defp valid_dhcp?(reports, services) do
    dhcp =
      for %{"type" => type} = service <- services,
          type in ~w(dhcpv4 dhcpv6),
          into: %{},
          do: {service["id"], service["desired_state"]}

    Enum.all?(reports, fn {id, report} ->
      (not Map.has_key?(report, "dhcp") and not Map.has_key?(report, "dhcp_error")) or
        Map.has_key?(dhcp, id)
    end) and
      Enum.all?(dhcp, fn {id, desired} ->
        case reports[id] do
          %{"state" => "running", "dhcp" => _} -> desired == "running"
          %{"state" => "stopped"} = report -> desired == "stopped" and map_size(report) == 1
          %{"state" => "error", "dhcp_error" => _} -> desired == "running"
          %{"state" => "error"} = report -> map_size(report) == 1
          _ -> false
        end
      end)
  end

  defp locked_worker(id) when is_binary(id) and byte_size(id) <= 64,
    do: Repo.one(from(w in Worker, where: w.id == ^id, lock: "FOR UPDATE"))

  defp locked_worker(_), do: nil
  defp new_token, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  defp hash(token), do: :crypto.hash(:sha256, token)
  defp error(code, message), do: %{code: code, message: message}
end
