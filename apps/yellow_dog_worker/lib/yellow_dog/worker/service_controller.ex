defmodule YellowDog.Worker.ServiceController do
  @moduledoc "Serializes a single service's preparation, lifecycle and runtime repair."
  use GenServer
  alias YellowDog.Worker.{Dhcp, DnsAdapter, FlowAudit, OwnedShutdown}
  alias YellowDog.Worker.Dns.{Log, LogPolicy, ProtocolAdapter}

  # This is the entire executable service allowlist; no input becomes an atom/module.
  defp adapter(%{"type" => "dns", "config" => %{"listen" => _}}), do: {:ok, ProtocolAdapter}
  defp adapter(%{"type" => "dns"}), do: {:ok, DnsAdapter}
  defp adapter(%{"type" => "flow_audit"}), do: {:ok, FlowAudit}
  defp adapter(%{"type" => type}) when type in ["dhcpv4", "dhcpv6"], do: {:ok, Dhcp}
  defp adapter(_), do: {:error, :unsupported_service}

  def requires_quiesce?(_from, %{"desired_state" => "stopped"}), do: true

  def requires_quiesce?(from, to) do
    case {adapter(from), adapter(to)} do
      {{:ok, ProtocolAdapter}, {:ok, ProtocolAdapter}} -> false
      {{:ok, DnsAdapter}, {:ok, DnsAdapter}} -> dns_binding(from) != dns_binding(to)
      {{:ok, Dhcp}, {:ok, Dhcp}} -> from != to
      {{:ok, FlowAudit}, {:ok, FlowAudit}} -> from["config"] != to["config"]
      _ -> true
    end
  end

  defp dns_binding(service), do: Map.take(service["config"], ~w(listen_address port))

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def apply(pid, service, resources, metadata \\ %{}),
    do: GenServer.call(pid, {:apply, service, resources, metadata}, 30_000)

  def status(pid), do: GenServer.call(pid, :status)
  def quiesce(pid), do: GenServer.call(pid, :quiesce, 10_000)

  def reload_dns_certificate(pid, id, revision) do
    GenServer.call(pid, {:reload_dns_certificate, id, revision}, 26_000)
  catch
    :exit, _ -> {:error, :dns_certificate_reload_failed}
  end

  def validate(service, resources) do
    with {:ok, module} <- adapter(service), do: module.validate(service, resources)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       service: nil,
       log_metadata: %{},
       resources: [],
       runtime: nil,
       repair_requested: nil,
       owned: [],
       applied: nil,
       applied_resources: nil,
       owner: hd(Process.get(:"$ancestors")),
       observer: Keyword.get(opts, :observer),
       dhcp_gate: opts[:dhcp_gate],
       audit_table: Keyword.get(opts, :audit_table),
       data_dir: Keyword.get(opts, :data_dir),
       adapter: nil,
       error: nil,
       starts: 0,
       suspended: false
     }}
  end

  @impl true
  def handle_call({:apply, service, resources, metadata}, _from, state) do
    {reply, state} = install(service, resources, metadata, state)
    {:reply, reply, %{state | repair_requested: nil}}
  end

  def handle_call(
        {:reload_dns_certificate, id, revision},
        _from,
        %{adapter: ProtocolAdapter} = state
      )
      when is_pid(state.runtime) do
    result =
      try do
        ProtocolAdapter.reload_certificate(state.runtime, id, revision)
      catch
        :exit, _ -> {:error, :dns_certificate_reload_failed}
      end

    state = %{state | owned: Map.get(observation(state), :owned_pids, state.owned)}
    notify_ownership(state)
    {:reply, result, state}
  end

  def handle_call({:reload_dns_certificate, _id, _revision}, _from, state),
    do: {:reply, :ok, state}

  def handle_call(:quiesce, _from, state) do
    {result, state} = stop_runtime(state)
    {:reply, result, %{state | suspended: true}}
  end

  def handle_call(:status, _from, state) do
    observation = observation(state)
    track_dns(state, observation)
    stopped = state.service && state.service["desired_state"] == "stopped"

    {:reply,
     %{
       desired: state.service,
       applied: state.applied,
       applied_resources: state.applied_resources,
       prepared_resources: identities(state.resources),
       process: alive?(state.runtime),
       runtime_pid: state.runtime,
       owned_pids: state.owned,
       ready:
         state.error == nil and state.service == state.applied and
           identities(state.resources) == state.applied_resources and
           if(stopped,
             do: not Enum.any?(state.owned, &alive?/1),
             else:
               observation[:ready] == true and
                 observation[:loaded_resources] == state.applied_resources
           ),
       active: observation,
       starts: state.starts,
       error: state.error
     }, state}
  end

  @impl true
  def handle_info({:dhcp_rebound, pid, owned}, %{runtime: pid, adapter: Dhcp} = state) do
    next = %{state | owned: owned}
    notify_ownership(next)
    # A plan repair attempted while the link was down may have revoked the
    # manager grant. Only the manager may reinstate it for the committed plan.
    if not Dhcp.Ingress.authorized?(state.dhcp_gate, pid), do: send(self(), {:repair, pid})
    {:noreply, next}
  end

  def handle_info({:dhcp_rebound, _, _}, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, %{runtime: pid} = state) do
    Log.general(state.log_metadata, :service_exited, %{reason: :runtime_exit})
    Process.send_after(self(), {:repair, pid}, 200)
    {:noreply, %{state | error: {:runtime_exit, reason}}}
  end

  # Another plan or an immediate repair can replace the runtime before the
  # delay elapses. A stale retry must not start a second plan transition.
  def handle_info({:repair, pid}, %{runtime: pid} = state), do: handle_info(:repair, state)
  def handle_info({:repair, _previous}, state), do: {:noreply, state}

  def handle_info(:repair, %{suspended: true} = state), do: {:noreply, state}

  # The observer can still be applying the first request when the timer fires.
  def handle_info(:repair, %{runtime: pid, repair_requested: pid} = state) when is_pid(pid),
    do: {:noreply, state}

  def handle_info(:repair, %{observer: observer} = state) when is_pid(observer) do
    send(observer, {:repair_service, self()})
    {:noreply, %{state | repair_requested: state.runtime}}
  end

  def handle_info(:repair, state) do
    {_reply, state} = install(state.service, state.resources, state.log_metadata, state)
    if state.error, do: Process.send_after(self(), :repair, 1000)
    {:noreply, state}
  end

  def handle_info({:EXIT, pid, reason}, %{owner: pid} = state),
    do: {:stop, {:owner_exited, reason}, state}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    case stop_runtime(state) do
      {:ok, _state} -> :ok
      {{:error, reason}, _state} -> exit(reason)
    end
  end

  defp install(nil, _resources, _metadata, state), do: {:ok, state}

  defp install(service, resources, metadata, state) do
    with {:ok, adapter} <- adapter(service),
         :ok <- adapter.validate(service, resources) do
      next = %{
        state
        | service: service,
          log_metadata: LogPolicy.metadata(service, metadata),
          resources: resources,
          adapter: adapter,
          suspended: false
      }

      cond do
        service["desired_state"] == "stopped" ->
          case stop_runtime(next) do
            {:ok, stopped} ->
              {:ok,
               %{stopped | applied: service, applied_resources: identities(resources), error: nil}}

            {error, stopped} ->
              {error, stopped}
          end

        alive?(state.runtime) and state.service == service and state.resources == resources and
          state.log_metadata == next.log_metadata and ready_configuration?(state, resources) ->
          confirm_runtime(next)

        alive?(state.runtime) and not requires_quiesce?(state.service, service) ->
          case adapter.update(state.runtime, adapter_service(next), resources) do
            :ok -> confirm_runtime(next)
            {:error, reason} -> {{:error, reason}, %{next | error: reason}}
          end

        true ->
          case stop_runtime(next) do
            {:ok, stopped} -> start_runtime(stopped)
            {error, stopped} -> {error, stopped}
          end
      end
    else
      {:error, reason} ->
        {{:error, reason}, %{state | error: reason}}
    end
  catch
    :exit, reason -> {{:error, reason}, %{state | error: reason}}
  end

  defp observation(%{runtime: pid, adapter: adapter}) when is_pid(pid) do
    if Process.alive?(pid), do: adapter.status(pid), else: %{}
  catch
    :exit, reason -> %{ready: false, error: {:runtime_unavailable, reason}}
  end

  defp observation(_), do: %{}
  defp alive?(pid), do: is_pid(pid) and Process.alive?(pid)

  defp ready_configuration?(state, resources) do
    status = observation(state)

    status[:ready] == true and status[:operational] != false and
      status[:loaded_resources] == identities(resources)
  end

  # Stamp only the adapter's copy. The normalized plan, digest and reported service
  # remain untouched, even for a revision-only update or a recovered target.
  defp adapter_service(state) do
    state.service
    |> Map.put(:log_metadata, state.log_metadata)
    |> Map.put(:audit_table, state.audit_table)
    |> Map.put(:dhcp_gate, state.dhcp_gate)
  end

  defp start_runtime(state) do
    case state.adapter.start_link(
           service: adapter_service(state),
           resources: state.resources,
           data_dir: state.data_dir
         ) do
      {:ok, pid} ->
        started = %{state | runtime: pid, owned: [pid], starts: state.starts + 1}
        notify_ownership(started)
        Log.general(state.log_metadata, :service_started)

        confirm_runtime(started)

      {:error, reason} ->
        Log.general(state.log_metadata, :service_start_failed, %{reason: :start_failed})
        {{:error, reason}, %{state | error: reason}}
    end
  end

  defp confirm_runtime(state) do
    current = observation(state)
    expected = identities(state.resources)
    observed = %{state | owned: Map.get(current, :owned_pids, state.owned)}
    notify_ownership(observed)

    cond do
      current[:ready] != true and not (state.adapter == Dhcp and current[:prepared] == true) ->
        reason = {:runtime_not_ready, current}
        {{:error, reason}, %{observed | error: reason}}

      current[:loaded_resources] != expected ->
        reason = {:loaded_resource_mismatch, expected, current[:loaded_resources]}
        {{:error, reason}, %{observed | error: reason}}

      true ->
        track_dns(state, current)
        {:ok, %{observed | applied: state.service, applied_resources: expected, error: nil}}
    end
  end

  # No calls into DNS from the collector. A restart or recovery resets its
  # warm-up clock. A dead provider is ignored even after an abrupt exit.
  defp track_dns(%{adapter: adapter, runtime: pid, audit_table: table}, observation)
       when adapter in [DnsAdapter, ProtocolAdapter] and is_pid(pid) and is_reference(table) do
    operational =
      observation[:ready] == true and observation[:operational] != false and
        (is_nil(observation[:protocols]) or
           Enum.any?(observation[:protocols], fn {_, s} -> s["state"] == "running" end))

    case :ets.lookup(table, :dns_provider) do
      [{:dns_provider, ^pid, _, ^operational}] -> :ok
      _ -> :ets.insert(table, {:dns_provider, pid, System.system_time(:millisecond), operational})
    end
  end

  defp track_dns(_, _), do: :ok

  defp stop_runtime(state) do
    case OwnedShutdown.stop(state.runtime, state.owned) do
      :ok ->
        if is_pid(state.runtime), do: Log.general(state.log_metadata, :service_stopped)
        stopped = %{state | runtime: nil, owned: [], error: nil}
        notify_ownership(stopped)
        {:ok, stopped}

      {:error, {:shutdown_failed, _result, remaining} = reason} = error ->
        Log.general(state.log_metadata, :service_stop_failed, %{reason: :shutdown_failed})
        failed = %{state | error: reason, owned: Enum.uniq(state.owned ++ remaining)}
        notify_ownership(failed)
        {error, failed}
    end
  end

  defp notify_ownership(%{observer: observer, owned: owned}) when is_pid(observer),
    do: send(observer, {:runtime_ownership, self(), owned})

  defp notify_ownership(_state), do: :ok

  defp identities(resources), do: Enum.map(resources, &Map.take(&1, ~w(id version digest)))
end
