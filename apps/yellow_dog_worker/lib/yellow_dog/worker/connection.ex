defmodule YellowDog.Worker.Connection do
  @moduledoc """
  Opt-in Management connection over the `worker:<id>` Phoenix channel at
  `/api/worker/connect`; execution and offline recovery remain local.

  The token travels only in the join payload, never in the upgrade request.
  Management pushes `"target"`; the Worker pushes `"report"` after each target
  and as a periodic heartbeat. Any socket, channel or join failure tears the
  client down and reconnects with exponential backoff.
  """
  use GenServer
  alias YellowDog.ConfigSpec
  alias YellowDog.ConfigSpec.LeasePage
  alias YellowDog.Worker.{FlowAudit, ServiceManager}

  @connect_timeout 10_000
  @await_interval 50
  @report_interval 15_000
  @max_lease_queries 4
  @lease_timeout 2_500
  @backoff {1_000, 30_000}
  @join_errors ~w(unauthorized unavailable invalid_report)

  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, Keyword.take(options, [:name]))

  def status(pid), do: GenServer.call(pid, :status)

  @impl true
  def init(options) do
    options = resolve(options)
    token = options[:token]
    if token == nil, do: raise("invalid managed bootstrap")
    worker_id = Keyword.fetch!(options, :worker_id)
    # The socket client is linked; its exit must reconnect, not crash us.
    Process.flag(:trap_exit, true)

    state = %{
      manager: Keyword.get(options, :manager, ServiceManager),
      worker_id: worker_id,
      # Kept in a closure so the token never appears in state dumps.
      credential: fn -> token end,
      impl: Keyword.get(options, :socket_impl, __MODULE__.Channel),
      socket_options: [
        name: Keyword.get(options, :socket_name, __MODULE__.Socket),
        url: socket_url(options[:management_url]),
        params: %{"worker_id" => worker_id},
        tls: tls(options)
      ],
      report_interval: Keyword.get(options, :report_interval_ms, @report_interval),
      backoff: Keyword.get(options, :backoff_ms, @backoff),
      phase: :idle,
      socket: nil,
      channel: nil,
      lease_queries: %{},
      deadline: nil,
      timer: nil,
      failures: 0,
      apply_error: nil,
      certificate_error: nil,
      connection_error: nil,
      connected: false
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call(:status, _from, state), do: {:reply, public_status(state), state}

  @impl true
  def handle_info(:connect, %{phase: :waiting} = state), do: {:noreply, connect(state)}

  def handle_info(:await_socket, %{phase: :connecting} = state) do
    case safe(fn -> state.impl.status(state.socket) end) do
      :connected ->
        {:noreply, join(state)}

      :connecting ->
        if System.monotonic_time(:millisecond) < state.deadline do
          Process.send_after(self(), :await_socket, @await_interval)
          {:noreply, state}
        else
          {:noreply, retry(state, "request_failed")}
        end

      _ ->
        {:noreply, retry(state, "request_failed")}
    end
  end

  def handle_info(:report, %{phase: :joined} = state),
    do: {:noreply, state |> push_report() |> schedule_report()}

  def handle_info(
        {__MODULE__.Channel, pid, "dhcp_lease_query",
         %{"request_id" => id, "scope" => scope, "options" => options} = request},
        %{channel: {pid, _}} = state
      )
      when is_binary(id) and byte_size(id) == 36 and is_map(scope) and map_size(request) == 3 do
    cond do
      not private_transport?(state) ->
        {:noreply, state}

      map_size(state.lease_queries) >= @max_lease_queries ->
        {:noreply, push_lease(state, id, %{"error" => "unavailable"})}

      true ->
        # Never copy the connection credentials into a reader or wait for a
        # busy lease writer on the heartbeat and target delivery path.
        context = Map.take(state, [:manager, :worker_id, :apply_error, :certificate_error])
        task = Task.async(fn -> lease_response(context, scope, options) end)
        timer = Process.send_after(self(), {:lease_timeout, task.ref}, @lease_timeout)
        {:noreply, put_in(state.lease_queries[task.ref], {task, id, timer})}
    end
  end

  def handle_info({ref, response}, %{lease_queries: queries} = state)
      when is_map_key(queries, ref) do
    {:noreply, finish_lease(state, ref, response)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{lease_queries: queries} = state)
      when is_map_key(queries, ref) do
    {:noreply, finish_lease(state, ref, %{"error" => "unavailable"})}
  end

  def handle_info({:lease_timeout, ref}, %{lease_queries: queries} = state)
      when is_map_key(queries, ref) do
    {task, _, _} = queries[ref]
    Process.exit(task.pid, :kill)
    {:noreply, finish_lease(state, ref, %{"error" => "unavailable"})}
  end

  def handle_info(
        {__MODULE__.Channel, pid, "flow_policies", payload},
        %{channel: {pid, _}} = state
      ) do
    # Plain WebSocket is only suitable for local loopback tests. Remote
    # policy delivery requires a verified TLS connection.
    if private_transport?(state) do
      safe(fn -> ServiceManager.sync_policies(state.manager, payload, pid) end)
    end

    {:noreply, state}
  end

  def handle_info({:flow_policy_status, pid, payload}, %{channel: {pid, _}} = state) do
    safe(fn -> state.impl.push(pid, "flow_policy_status", payload) end)
    {:noreply, state}
  end

  def handle_info(
        {__MODULE__.Channel, pid, "target", %{"error" => "dhcp_requires_tls"}},
        %{channel: {pid, _}} = state
      ) do
    {:noreply,
     state |> cancel_leases() |> Map.put(:apply_error, "dhcp_requires_tls") |> push_report()}
  end

  def handle_info({__MODULE__.Channel, pid, "target", payload}, %{channel: {pid, _}} = state) do
    target = if is_map(payload), do: Map.get(payload, "target", :invalid), else: :invalid
    {:noreply, state |> cancel_leases() |> apply_target(target) |> push_report()}
  end

  def handle_info(
        {__MODULE__.Channel, pid, "dns_certificates", payload},
        %{channel: {pid, _}} = state
      ) do
    {:noreply, state |> apply_certificates(payload) |> push_report()}
  end

  def handle_info({__MODULE__.Channel, pid, event, _}, %{channel: {pid, _}} = state)
      when event in ["phx_close", "phx_error"],
      do: {:noreply, retry(state, "disconnected")}

  def handle_info({:DOWN, ref, :process, _, _}, %{channel: {_, ref}} = state),
    do: {:noreply, retry(state, "disconnected")}

  def handle_info({:EXIT, pid, _}, %{socket: pid} = state),
    do: {:noreply, retry(state, "disconnected")}

  # Stale timers, replies to asynchronous report pushes and exits of retired clients.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    teardown(state)
    :ok
  end

  @impl true
  def format_status(status) do
    status = Map.put(status, :state, "[redacted Worker connection]")

    case status do
      %{message: {__MODULE__.Channel, _pid, event, _payload}}
      when event in ~w(dns_certificates dhcp_lease_query target) ->
        Map.put(status, :message, "[redacted Worker payload]")

      %{message: {ref, _}} when is_reference(ref) ->
        Map.put(status, :message, "[redacted Worker response]")

      _ ->
        status
    end
  end

  defp resolve(options) do
    case options[:bootstrap_path] do
      nil ->
        options

      path ->
        with {:ok, bootstrap} <- YellowDog.Worker.Bootstrap.load(path),
             {:ok, credentials} <-
               ServiceManager.connection_credentials(options[:manager] || ServiceManager) do
          options
          |> Keyword.merge(bootstrap[:connection] || [])
          |> Keyword.merge(Map.to_list(credentials))
        else
          _ -> []
        end
    end
  end

  defp connect(state) do
    case safe(fn -> state.impl.open(state.socket_options) end) do
      {:ok, socket} ->
        send(self(), :await_socket)

        %{
          state
          | phase: :connecting,
            socket: socket,
            deadline: System.monotonic_time(:millisecond) + @connect_timeout
        }

      _ ->
        retry(state, "request_failed")
    end
  end

  defp join(state) do
    topic = "worker:" <> state.worker_id

    result =
      with {:ok, status} <- manager_status(state) do
        payload = %{"token" => state.credential.(), "report" => report(state, status)}
        safe(fn -> state.impl.join(state.socket, topic, payload) end)
      end

    case result do
      {:ok, channel} when is_pid(channel) ->
        ref = Process.monitor(channel)

        schedule_report(%{
          state
          | phase: :joined,
            channel: {channel, ref},
            connected: true,
            connection_error: nil,
            failures: 0
        })

      {:error, :manager_unavailable} ->
        retry(state, "manager_unavailable")

      {:error, code} when code in @join_errors ->
        retry(state, code)

      _ ->
        retry(state, "request_failed")
    end
  end

  defp retry(state, error) do
    state = teardown(state)
    {minimum, maximum} = state.backoff
    base = min(minimum * Integer.pow(2, state.failures), maximum)
    # Up to 20% jitter spreads reconnecting Workers; it is subtracted at the
    # cap so no delay ever exceeds the maximum.
    jitter = :rand.uniform(div(base, 5) + 1) - 1
    delay = if base + jitter <= maximum, do: base + jitter, else: maximum - jitter

    %{
      state
      | phase: :waiting,
        timer: Process.send_after(self(), :connect, delay),
        failures: min(state.failures + 1, 16),
        connected: false,
        connection_error: error
    }
  end

  defp teardown(state) do
    state = cancel_leases(state)
    if state.timer, do: Process.cancel_timer(state.timer)

    case state.channel do
      {_, ref} -> Process.demonitor(ref, [:flush])
      nil -> :ok
    end

    if state.socket, do: safe(fn -> state.impl.close(state.socket) end)
    %{state | phase: :idle, socket: nil, channel: nil, deadline: nil, timer: nil}
  end

  defp schedule_report(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :report, state.report_interval)}
  end

  defp push_report(%{channel: {channel, _}} = state) do
    with {:ok, status} <- manager_status(state) do
      safe(fn -> state.impl.push(channel, "report", report(state, status)) end)
      push_audit(state, channel, status)
    end

    state
  end

  defp apply_target(state, target) do
    case manager_status(state) do
      {:ok, status} ->
        result =
          try do
            accept_target(target, status, state)
          rescue
            _ -> {:error, :apply_failed}
          catch
            :exit, _ -> {:error, :apply_failed}
          end

        case result do
          :ok -> %{state | apply_error: nil}
          {:error, reason} -> %{state | apply_error: Atom.to_string(reason)}
        end

      {:error, _} ->
        state
    end
  end

  defp manager_status(state) do
    {:ok, ServiceManager.status(state.manager)}
  catch
    :exit, _ -> {:error, :manager_unavailable}
  end

  defp apply_certificates(state, %{"certificates" => certificates})
       when is_list(certificates) and length(certificates) in 1..3 do
    errors =
      Enum.reduce(certificates, [], fn certificate, errors ->
        case safe(fn -> ServiceManager.install_dns_certificate(state.manager, certificate) end) do
          {:ok, _} -> errors
          {:error, :invalid_dns_certificate} -> ["invalid_dns_certificate" | errors]
          {:error, :dns_certificate_reload_failed} -> ["dns_certificate_reload_failed" | errors]
          _ -> ["dns_certificate_storage_failed" | errors]
        end
      end)

    %{state | certificate_error: List.first(errors)}
  end

  defp apply_certificates(state, _payload),
    do: %{state | certificate_error: "invalid_dns_certificate"}

  # Adapter failures are reduced to an atom so neither the join payload nor
  # exception arguments can reach a crash report.
  defp safe(fun) do
    fun.()
  rescue
    _ -> {:error, :request_failed}
  catch
    _, _ -> {:error, :request_failed}
  end

  defp socket_url(url) when is_binary(url) do
    uri = URI.parse(url)
    scheme = if uri.scheme == "https", do: "wss", else: "ws"
    port = if uri.port == URI.default_port(uri.scheme), do: nil, else: uri.port

    URI.to_string(%URI{
      scheme: scheme,
      host: uri.host,
      port: port,
      path: "/api/worker/connect"
    })
  end

  defp socket_url(_), do: nil

  defp tls(options) do
    if is_binary(options[:management_url]) and
         URI.parse(options[:management_url]).scheme == "https" do
      ca =
        case options[:tls_ca_file] do
          nil -> [cacerts: :public_key.cacerts_get()]
          path -> [cacertfile: String.to_charlist(path)]
        end

      client =
        if options[:tls_cert_file] && options[:tls_key_file] do
          [
            certfile: String.to_charlist(options[:tls_cert_file]),
            keyfile: String.to_charlist(options[:tls_key_file])
          ]
        else
          []
        end

      [verify: :verify_peer] ++ ca ++ client
    else
      []
    end
  end

  # Keep observation data out of heartbeat persistence and administrative logs.
  defp push_audit(
         %{apply_error: nil, certificate_error: nil} = state,
         channel,
         %{ready: true} = status
       ) do
    with %{"id" => id, "desired_state" => "running"} <- audit_service(status.desired),
         %{ready: true, runtime_pid: pid} when is_pid(pid) <- status.services[id] do
      safe(fn ->
        payload = FlowAudit.snapshot(pid)
        state.impl.push(channel, "flow_audit", payload)
      end)
    end
  end

  defp push_audit(_, _, _), do: :ok

  defp audit_service(nil), do: nil
  defp audit_service(plan), do: Enum.find(plan["services"], &(&1["type"] == "flow_audit"))

  defp report(state, status) do
    plan = status.desired
    digest = if plan, do: elem(ConfigSpec.plan_digest(plan), 1)

    %{
      "worker_id" => state.worker_id,
      "capabilities" => ConfigSpec.capabilities(plan),
      "services" =>
        Map.new(status.services, fn {id, service} ->
          observed =
            cond do
              service[:ready] != true -> "error"
              get_in(service, [:applied, "desired_state"]) == "stopped" -> "stopped"
              true -> "running"
            end

          {id, runtime_report(observed, service)}
        end),
      "applied_revision" => if(plan, do: plan["revision"]),
      "applied_digest" => digest,
      "apply_error" => state.apply_error || state.certificate_error
    }
  end

  defp runtime_report("running", %{applied: %{"type" => type}, active: active})
       when type in ~w(dhcpv4 dhcpv6) do
    %{"state" => "running", "dhcp" => ConfigSpec.DhcpReport.counters(active)}
  end

  defp runtime_report("error", %{desired: %{"type" => type}} = service)
       when type in ~w(dhcpv4 dhcpv6) do
    reason = get_in(service, [:active, :error]) || service[:error]
    %{"state" => "error", "dhcp_error" => ConfigSpec.DhcpReport.error(reason)}
  end

  defp runtime_report(state, service),
    do: service_report(state, get_in(service, [:active, :protocols]))

  defp private_transport?(state) do
    uri = URI.parse(state.socket_options[:url])
    uri.scheme == "wss" or uri.host in ["127.0.0.1", "::1"]
  end

  defp cancel_leases(state) do
    for {ref, {task, _, timer}} <- state.lease_queries do
      Process.cancel_timer(timer)
      Process.demonitor(ref, [:flush])
      Process.exit(task.pid, :kill)
    end

    %{state | lease_queries: %{}}
  end

  defp finish_lease(state, ref, response) do
    {{_, id, timer}, remaining} = Map.pop!(state.lease_queries, ref)
    Process.cancel_timer(timer)
    Process.demonitor(ref, [:flush])
    push_lease(%{state | lease_queries: remaining}, id, response)
  end

  defp push_lease(%{channel: {pid, _}} = state, id, response) do
    response =
      if state.apply_error || state.certificate_error, do: %{"error" => "stale"}, else: response

    safe(fn -> state.impl.push(pid, "dhcp_lease_page", Map.put(response, "request_id", id)) end)
    state
  end

  defp lease_response(state, scope, opts) do
    with nil <- state.apply_error || state.certificate_error,
         %{"worker_id" => id, "type" => type, "revision" => _, "service_id" => _}
         when id == state.worker_id and map_size(scope) == 4 <- scope,
         {:ok, options} <- LeasePage.options(opts),
         {:ok, page} <- YellowDog.Worker.dhcp_leases(type, options, state.manager),
         true <- LeasePage.valid?(page, scope, options) do
      %{"page" => page}
    else
      {:error, reason} when reason in [:not_running, :unavailable] ->
        %{"error" => Atom.to_string(reason)}

      _ ->
        %{"error" => "stale"}
    end
  end

  defp service_report("running", protocols) when is_map(protocols) do
    states = Enum.map(protocols, fn {_, value} -> value["state"] end)

    state =
      cond do
        "error" in states and "running" in states -> "partial"
        "error" in states -> "error"
        "running" in states -> "running"
        true -> "stopped"
      end

    %{"state" => state, "protocols" => protocols}
  end

  defp service_report(state, _protocols), do: %{"state" => state}

  defp accept_target(nil, _status, _state), do: :ok

  defp accept_target(%{"revision" => revision, "digest" => digest, "plan" => plan}, status, state) do
    with true <- is_integer(revision) and revision > 0,
         {:ok, normalized} <- ConfigSpec.normalize_managed_plan(plan),
         true <-
           normalized["worker_id"] == state.worker_id and normalized["revision"] == revision,
         {:ok, actual_digest} <- ConfigSpec.plan_digest(normalized),
         true <- actual_digest == digest,
         true <-
           private_transport?(state) or
             not Enum.any?(normalized["services"], &(&1["type"] in ~w(dhcpv4 dhcpv6))),
         :ok <- fresh_target(status.desired, revision, digest),
         {:ok, _} <- YellowDog.Worker.submit_plan(normalized, state.manager) do
      :ok
    else
      {:error, :stale_target} -> {:error, :stale_target}
      {:error, :revision_conflict} -> {:error, :invalid_target}
      {:error, _} -> {:error, :apply_failed}
      _ -> {:error, :invalid_target}
    end
  end

  defp accept_target(_, _, _), do: {:error, :invalid_target}

  defp fresh_target(nil, _, _), do: :ok

  defp fresh_target(plan, revision, digest) do
    {:ok, active_digest} = ConfigSpec.plan_digest(plan)

    cond do
      revision < plan["revision"] -> {:error, :stale_target}
      revision == plan["revision"] and digest != active_digest -> {:error, :revision_conflict}
      true -> :ok
    end
  end

  defp public_status(state) do
    state
    |> Map.take([:connected, :connection_error])
    |> Map.put(:apply_error, state.apply_error || state.certificate_error)
  end
end
