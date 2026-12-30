defmodule YellowDog.Management.FlowAudit do
  @moduledoc """
  Recent, bounded Worker observations. One in-memory snapshot per Worker.
  Snapshots are never written to reports, configuration targets or command receipts.
  Only validated incident evidence can be retained by explicit target policy.
  """
  use GenServer

  alias YellowDog.Management.{Access, Domain, FlowAlerts, WorkerConnections}

  @capacity 128
  @ttl_ms 60_000
  @max_counter 18_446_744_073_709_551_615
  @derive {Inspect, except: [:rows, :alerts]}
  defstruct [
    :version,
    :revision,
    :service_id,
    :captured_at_ms,
    :dropped,
    :rows,
    :lease_status,
    :dns_status,
    alerts: []
  ]

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  # Both identities are bound to the authenticated socket. The most recent
  # successful report and the latest confirmed target must agree on this service.
  def accept(worker_id, token, reported, payload) do
    with {:ok, snapshot} <- decode(payload),
         true <- reported == {snapshot.revision, snapshot.service_id},
         {:ok, connection} <- WorkerConnections.authenticated_connection(worker_id, token),
         {:ok, config} <- active_config(worker_id, connection, snapshot) do
      case GenServer.call(__MODULE__, {:put, worker_id, snapshot}) do
        :accepted -> persist(worker_id, token, snapshot, Map.get(config, "history_days", 0))
        :older -> :ok
        :unavailable -> :unavailable
      end
    else
      :unauthorized -> :unauthorized
      _ -> :invalid
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  def forget(worker_id), do: GenServer.cast(__MODULE__, {:forget, worker_id})

  # Run the transaction in this Worker's channel, never the shared cache.
  # Notify only after commit. PubSub carries no addresses or device labels.
  defp persist(_, _, _, 0), do: :ok
  defp persist(_, _, %{alerts: []}, _), do: :ok

  defp persist(id, token, snapshot, days) do
    # A token rotation or target publication may have won the Worker lock
    # while this channel was waiting for the cache or a database connection.
    verify = fn ->
      with {:ok, worker} <- WorkerConnections.authenticated_connection(id, token),
           {:ok, %{"history_days" => ^days}} <- active_config(id, worker, snapshot) do
        :ok
      else
        :unauthorized -> :unauthorized
        _ -> :invalid
      end
    end

    case FlowAlerts.record(id, snapshot, days, verify) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Phoenix.PubSub.broadcast(
          YellowDog.ManagementUI.PubSub,
          "flow_alerts:" <> id,
          {:flow_alerts, id, count}
        )

      {:error, reason} when reason in [:invalid, :unauthorized] ->
        reason

      {:error, _} ->
        :unavailable
    end
  end

  defp active_config(
         worker_id,
         connection,
         %{revision: revision, service_id: service_id} = sample
       ) do
    with %{
           "connection_status" => "connected",
           "apply_error" => nil,
           "applied_revision" => ^revision
         } <- connection,
         "running" <- get_in(connection, ["reported_services", service_id, "state"]),
         {:ok, %{"revision" => ^revision, "plan" => plan}} <- Domain.get_target(worker_id) do
      case Enum.find(plan["services"], &(&1["id"] == service_id)) do
        %{"type" => "flow_audit", "desired_state" => "running", "config" => config} ->
          if matches_sources?(sample, config, plan, connection), do: {:ok, config}

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  # The exporter cannot claim DHCP or complete DNS coverage independently
  # of the published services and their latest runtime observations.
  defp matches_sources?(%{version: 1}, config, _, _),
    do:
      config["lease_source"] not in ["opnsense", "native"] and
        Map.get(config, "history_days", 0) == 0

  defp matches_sources?(sample, config, plan, connection) do
    leases_enabled = config["lease_source"] in ["local", "opnsense", "native"]
    reported_leases = sample.lease_status != "disabled"

    reported_leases == leases_enabled and
      (config["lease_source"] != "native" or sample.lease_status != "ready" or
         running_service?(plan, connection, ~w(dhcpv4 dhcpv6))) and
      (sample.dns_status != "ready" or
         (sample.lease_status in ["disabled", "ready"] and
            running_service?(plan, connection, ["dns"])))
  end

  defp running_service?(plan, connection, types) do
    Enum.any?(plan["services"], fn service ->
      service["type"] in types and service["desired_state"] == "running" and
        get_in(connection, ["reported_services", service["id"], "state"]) == "running"
    end)
  end

  def snapshot(caller, worker) do
    with :ok <- Access.authorize(caller, "config:read"),
         :ok <- Access.authorize(caller, "audit:read"),
         %{"id" => id} <- worker,
         %__MODULE__{} = sample <- GenServer.call(__MODULE__, {:get, id}),
         {:ok, _} <- active_config(id, worker, sample) do
      sample
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp decode(
         %{
           "version" => version,
           "service_id" => service,
           "revision" => revision,
           "captured_at_ms" => captured,
           "dropped" => dropped,
           "rows" => rows
         } = payload
       )
       when version in [1, 2] and is_binary(service) and byte_size(service) in 1..64 and
              is_integer(revision) and revision in 1..2_147_483_647 and is_integer(captured) and
              is_integer(dropped) and dropped in 0..@max_counter and is_list(rows) and
              length(rows) <= 32 do
    if fresh?(captured) and valid_analysis?(payload) and Enum.all?(rows, &valid_row?(&1, payload)) do
      {:ok,
       %__MODULE__{
         version: version,
         service_id: service,
         revision: revision,
         captured_at_ms: captured,
         dropped: dropped,
         rows: rows,
         lease_status: payload["lease_status"],
         dns_status: payload["dns_status"],
         alerts: Map.get(payload, "alerts", [])
       }}
    end
  end

  defp decode(_), do: nil

  defp valid_analysis?(%{"version" => 1} = payload), do: map_size(payload) == 6

  defp valid_analysis?(
         %{"version" => 2, "lease_status" => leases, "dns_status" => dns, "alerts" => alerts} =
           payload
       )
       when map_size(payload) == 9 and leases in ~w(disabled ready unavailable invalid) and
              dns in ~w(disabled warming degraded ready) and is_list(alerts) and
              length(alerts) <= 24,
       do: Enum.all?(alerts, &valid_alert?(&1, payload))

  defp valid_analysis?(_), do: false

  defp valid_row?(
         %{
           "device" => device,
           "peer" => peer,
           "domains" => domains,
           "upload_bytes" => up,
           "download_bytes" => down,
           "flows" => flows,
           "last_seen_ms" => seen
         } = row,
         payload
       )
       when is_binary(device) and byte_size(device) in 1..64 and
              is_list(domains) and length(domains) <= 3 do
    in_window?(seen, payload) and Enum.all?([up, down, flows], &counter?/1) and
      Enum.all?(domains, &domain?/1) and
      case payload["version"] do
        1 -> map_size(row) == 7 and (ip?(device) or label?(device)) and ip?(peer)
        2 -> map_size(row) == 8 and valid_device?(row, payload) and canonical_ip?(peer)
      end
  end

  defp valid_row?(_, _), do: false

  defp valid_alert?(
         %{"kind" => kind, "peer" => peer, "observed_at_ms" => seen, "evidence" => evidence} =
           alert,
         payload
       )
       when map_size(alert) == 6 do
    in_window?(seen, payload) and valid_device?(alert, payload) and
      valid_evidence?(kind, peer, evidence, payload["dns_status"])
  end

  defp valid_alert?(_, _), do: false

  defp valid_evidence?("dns_bypass", peer, %{"connections" => n} = evidence, "ready"),
    do: map_size(evidence) == 1 and canonical_ip?(peer) and counter?(n) and n >= 3

  defp valid_evidence?(
         "asymmetric_upload",
         nil,
         %{"upload_bytes" => up, "download_bytes" => down} = evidence,
         _
       ),
       do: map_size(evidence) == 2 and counter?(up) and counter?(down)

  defp valid_evidence?(
         "beaconing",
         peer,
         %{
           "port" => port,
           "protocol" => protocol,
           "connections" => n,
           "interval_ms" => interval,
           "jitter_ms" => jitter
         } = evidence,
         _
       ) do
    map_size(evidence) == 5 and canonical_ip?(peer) and port in 1..65_535 and
      protocol in ["tcp", "udp"] and counter?(n) and n >= 6 and
      interval in 1..300_999 and jitter in 0..300_999
  end

  defp valid_evidence?(_, _, _, _), do: false

  defp valid_device?(%{"device" => device, "identity" => identity}, payload)
       when is_binary(device) and byte_size(device) in 1..64 do
    case identity do
      "static" ->
        label?(device)

      "ip" ->
        canonical_ip?(device)

      "lease" ->
        payload["lease_status"] != "disabled" and Regex.match?(~r/\Adhcp-[a-f0-9]{16}\z/, device)

      _ ->
        false
    end
  end

  defp valid_device?(_, _), do: false

  defp in_window?(seen, %{"captured_at_ms" => captured}),
    do: is_integer(seen) and seen >= captured - 300_000 and seen <= captured + 999

  defp counter?(n), do: is_integer(n) and n in 0..@max_counter
  defp label?(name), do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, name)

  defp canonical_ip?(value) when is_binary(value) and byte_size(value) in 1..45 do
    case :inet.parse_strict_address(String.to_charlist(value)) do
      {:ok, ip} -> to_string(:inet.ntoa(ip)) == value
      _ -> false
    end
  end

  defp canonical_ip?(_), do: false

  defp ip?(value) when is_binary(value) and byte_size(value) in 1..45,
    do: match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(value)))

  defp ip?(_), do: false

  defp domain?(name) when is_binary(name) and byte_size(name) in 1..254,
    do: Regex.match?(~r/\A[A-Za-z0-9_-]{1,63}(?:\.[A-Za-z0-9_-]{1,63})*\.?\z/, name)

  defp domain?(_), do: false

  defp fresh?(captured), do: (System.system_time(:millisecond) - captured) in -5_000..@ttl_ms

  @impl true
  def init(state) do
    Process.send_after(self(), :sweep, 5_000)
    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 5_000)
    {:noreply, Map.filter(state, fn {_, sample} -> fresh?(sample.captured_at_ms) end)}
  end

  @impl true
  def handle_cast({:forget, id}, state), do: {:noreply, Map.delete(state, id)}

  @impl true
  def handle_call({:put, id, sample}, _, state) do
    previous = state[id]

    cond do
      is_nil(previous) and map_size(state) >= @capacity ->
        {:reply, :unavailable, state}

      # An identical retry can finish a failed SQL write. The incident key
      # prevents a second notification after a lost acknowledgement.
      previous == sample ->
        {:reply, :accepted, state}

      previous &&
          {previous.revision, previous.captured_at_ms} >= {sample.revision, sample.captured_at_ms} ->
        {:reply, :older, state}

      true ->
        {:reply, :accepted, Map.put(state, id, sample)}
    end
  end

  def handle_call({:get, id}, _, state) do
    sample = state[id]

    if sample && fresh?(sample.captured_at_ms),
      do: {:reply, sample, state},
      else: {:reply, nil, Map.delete(state, id)}
  end
end
