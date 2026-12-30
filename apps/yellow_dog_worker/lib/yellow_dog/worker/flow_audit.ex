defmodule YellowDog.Worker.FlowAudit do
  @moduledoc """
  Optional read-only NetFlow collector. One bounded input queue and one owner
  per Worker keep templates, DNS observations and counters local to a binding.
  Only explicit snapshot requests return device details.
  """
  use GenServer

  alias YellowDog.Worker.Dhcp.Identities
  alias YellowDog.Worker.FlowAudit.{Check, Ingress, LeaseSource, NetFlowV9, Window}
  alias YellowDog.Worker.OwnedShutdown

  @input_limit 512
  @prune_ms 15_000
  @poll_timeout_ms 10_000
  @lost [
    :invalid_packet,
    :future_packet,
    :stale_packet,
    :unsupported_template,
    :missing_template,
    :capacity,
    :skipped_set,
    :unauthorized_exporter
  ]

  def start_link(options), do: GenServer.start_link(__MODULE__, options)
  def status(pid), do: GenServer.call(pid, :status)
  def update(pid, service, []), do: GenServer.call(pid, {:update, service})
  def snapshot(pid), do: GenServer.call(pid, :snapshot, 1_000)

  def validate(%{"type" => "flow_audit", "config" => config}, []) do
    with {:ok, _, _, _} <- parse_binding(config), do: :ok
  end

  def validate(_, _), do: {:error, :invalid_service}

  defp parse_binding(%{"listen_address" => listen, "port" => port, "exporter" => exporter})
       when is_binary(listen) and is_binary(exporter) and port in 1..65_535 do
    with {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(listen)),
         {:ok, peer} <- :inet.parse_strict_address(String.to_charlist(exporter)),
         true <- tuple_size(ip) == tuple_size(peer) do
      {:ok, ip, port, peer}
    else
      _ -> {:error, :invalid_address}
    end
  end

  defp parse_binding(_), do: {:error, :invalid_service}

  # Admission happens in producers. No synchronous call from a DNS handler,
  # and an input cannot enter the mailbox without reserving a slot first.
  @doc false
  def offer({pid, counters}, event) do
    if :atomics.add_get(counters, 1, 1) <= @input_limit do
      send(pid, {:input, event})
    else
      :atomics.sub(counters, 1, 1)
      :atomics.add(counters, 2, 1)
    end

    :ok
  end

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    service = Keyword.fetch!(options, :service)
    config = service["config"]
    target = {self(), :atomics.new(3, [])}

    with {:ok, ip, port, exporter} <- parse_binding(config),
         {:ok, endpoint} <- Ingress.open(ip, port, exporter, target) do
      table = service[:audit_table]
      if table, do: :ets.insert(table, {:observer, target})
      t = now()
      source = LeaseSource.new(config, options[:data_dir])
      {source, window} = LeaseSource.refresh(source, Window.new(config, t), t)
      Process.send_after(self(), :prune, @prune_ms)

      {:ok,
       %{
         service: service,
         data_dir: options[:data_dir],
         last_datagram: nil,
         endpoint: endpoint,
         owned: OwnedShutdown.tree(endpoint),
         address: {ip, port},
         target: target,
         templates: NetFlowV9.new(),
         window: window,
         source: source,
         poll: start_poll(source),
         previous_loss: 0,
         counters: %{},
         owner: hd(Process.get(:"$ancestors"))
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_info({:input, event}, state) do
    :atomics.sub(elem(state.target, 1), 1, 1)
    {:noreply, input(event, state)}
  end

  def handle_info(:prune, state) do
    Process.send_after(self(), :prune, @prune_ms)
    t = now()
    {source, window} = LeaseSource.refresh(state.source, Window.prune(state.window, t), t)
    {:noreply, %{state | window: window, source: source, poll: state.poll || start_poll(source)}}
  end

  def handle_info({ref, result}, %{poll: {%Task{ref: ref}, _}} = state) do
    Process.demonitor(ref, [:flush])
    finish_poll(state, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{poll: {%Task{ref: ref}, _}} = state),
    do: finish_poll(state, :unavailable)

  def handle_info({:poll_timeout, ref}, %{poll: {%Task{ref: ref}, _}} = state) do
    cancel_poll(state.poll)
    finish_poll(state, :unavailable)
  end

  def handle_info({:EXIT, pid, reason}, state) when pid in [state.owner, state.endpoint],
    do: {:stop, {:dependency_exit, reason}, state}

  def handle_info(_, state), do: {:noreply, state}

  # The linked task owns the socket and credentials. A stale completion or
  # timeout can only affect the poll with the corresponding monitor reference.
  defp start_poll(%{gateway: gateway}) do
    task = Task.async(fn -> LeaseSource.fetch(gateway) end)
    timer = Process.send_after(self(), {:poll_timeout, task.ref}, @poll_timeout_ms)
    {task, timer}
  end

  defp start_poll(_), do: nil

  defp cancel_poll(nil), do: :ok
  defp cancel_poll({task, _}), do: Task.shutdown(task, :brutal_kill)

  defp finish_poll(%{poll: {_, timer}} = state, result) do
    Process.cancel_timer(timer)
    {source, window} = LeaseSource.complete(state.source, state.window, now(), result)
    {:noreply, %{state | source: source, window: window, poll: nil}}
  end

  defp input({:datagram, ip, packet, received}, state) do
    {templates, records, counts} = NetFlowV9.decode(state.templates, ip, packet, received)
    counts = Map.merge(counts, %{datagrams: 1, records: length(records)})

    %{
      state
      | templates: templates,
        last_datagram: {received, counts},
        counters: Map.merge(state.counters, counts, fn _, a, b -> a + b end),
        window: Window.ingest(state.window, records, received)
    }
  end

  defp input({:dns, client, name, addresses, observed}, state) do
    window = Window.observe(state.window, client, name, addresses, observed)
    %{state | window: window, counters: Map.update(state.counters, :dns, 1, &(&1 + 1))}
  end

  @impl true
  def handle_call({:update, service}, _, state) do
    if service["config"] == state.service["config"] do
      {:reply, :ok, %{state | service: service}}
    else
      {:reply, {:error, :listener_change_requires_restart}, state}
    end
  end

  def handle_call(:status, _, state) do
    {ip, port} = state.address
    info = Abyss.Endpoint.info(state.endpoint)
    ready = match?({:ok, %{local_endpoint: {^ip, ^port}}}, info)

    {:reply,
     %{
       ready: ready,
       owned_pids: [self() | state.owned],
       loaded_resources: [],
       listeners: %{udp: ready},
       listen_address: state.service["config"]["listen_address"],
       port: port,
       counters: counters(state, info)
     }, state}
  end

  def handle_call({:flow_check, probe}, _, state) do
    t = now()
    {observed_state, counts} = observe_loss(state, t)
    observed = Check.observe(observed_state, counts, provider(observed_state), probe, t)
    {:reply, {observed, state.data_dir}, state}
  end

  def handle_call(:snapshot, _, state) do
    t = now()
    {state, counts} = observe_loss(state, t)
    summary = Window.snapshot(state.window, t, provider(state))

    losses =
      Map.take(counts, @lost ++ [:overload, :transport_dropped]) |> Map.values() |> Enum.sum()

    {:reply,
     %{
       "version" => 2,
       "lease_status" => Atom.to_string(state.source.status),
       "dns_status" => Atom.to_string(summary.dns_status),
       "alerts" => summary.alerts,
       "service_id" => state.service["id"],
       "revision" => get_in(state.service, [:log_metadata, :config_revision]),
       "captured_at_ms" => t,
       "dropped" => losses + summary.dropped,
       "rows" => summary.rows
     }, state}
  end

  defp observe_loss(state, t) do
    counts = counters(state, Abyss.Endpoint.info(state.endpoint))
    loss = counts.overload + counts.transport_dropped
    window = if loss != state.previous_loss, do: Window.loss(state.window, t), else: state.window
    {native_sources(%{state | window: window, previous_loss: loss}), counts}
  end

  # No polling or mailbox messages for local leases. Resolve the current
  # authorization and live ETS handles on each status/probe request.
  defp native_sources(%{source: %{native: true}} = state) do
    {sources, since} = Identities.sources(state.service[:audit_table])
    status = if since, do: :ready, else: :unavailable
    source = %{state.source | status: status, ready_since: since}
    %{state | source: source, window: %{state.window | native: sources}}
  end

  defp native_sources(state), do: state

  defp provider(state) do
    table = state.service[:audit_table]

    with true <- is_reference(table),
         [{:dns_provider, pid, since, operational}] <- :ets.lookup(table, :dns_provider),
         true <- Process.alive?(pid) do
      if operational and state.source.status in [:disabled, :ready],
        do: {:running, max(since, state.source[:ready_since] || 0)},
        else: :degraded
    else
      _ -> :disabled
    end
  rescue
    ArgumentError -> :disabled
  end

  defp counters(state, info) do
    {received, dropped} =
      case info do
        {:ok, %{received: n, dropped: lost}} -> {n, lost}
        _ -> {0, 0}
      end

    {_, ref} = state.target

    Map.merge(state.counters, %{
      pending: :atomics.get(ref, 1),
      window_dropped: state.window.dropped,
      excluded: state.window.excluded,
      overload: :atomics.get(ref, 2),
      unauthorized_exporter: :atomics.get(ref, 3),
      transport_received: received,
      transport_dropped: dropped
    })
  end

  @impl true
  def terminate(_, state) do
    detach(state.service[:audit_table], state.target)
    cancel_poll(state.poll)
    OwnedShutdown.stop(state.endpoint, state.owned)
  end

  defp detach(nil, _), do: :ok

  defp detach(table, target) do
    :ets.delete_object(table, {:observer, target})
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {field, _} when field in [:state, :message, :log] -> {field, :redacted}
      field -> field
    end)
  end

  defp now, do: System.system_time(:millisecond)
end
