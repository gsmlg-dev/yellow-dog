defmodule YellowDog.Worker.Dhcp do
  @moduledoc """
  One local single-writer process per family. A bound endpoint is prepared,
  but only the manager can grant it permission to serve after plan commit.
  """
  use GenServer
  alias YellowDog.Worker.Dhcp.{Identities, Ingress, Metrics, Pool, Store, V4, V6}

  @probe_ms 1_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def leases(pid), do: GenServer.call(pid, :leases, 1_500)
  def status(pid), do: GenServer.call(pid, :status)
  # A change to the service itself always quiesces the previous runtime.
  def update(pid, service, []), do: GenServer.call(pid, {:update, service["config"]})

  def validate(%{"type" => type, "config" => config}, []) when type in ["dhcpv4", "dhcpv6"] do
    case YellowDog.ConfigSpec.Dhcp.normalize(type, config, []) do
      {:ok, ^config} -> :ok
      _ -> {:error, :invalid_dhcp_service}
    end
  end

  def validate(_, _), do: {:error, :invalid_dhcp_service}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    service = Keyword.fetch!(opts, :service)
    type = service["type"]
    gate = service[:dhcp_gate]
    clock = :erlang.time_offset(:second)

    with true <- is_reference(gate),
         :ok <- validate(service, opts[:resources]),
         config = Pool.prepare(service["config"]),
         {:ok, path, pool} <- Store.open(opts[:data_dir], type, config, now()),
         {:ok, index} <- Ingress.interface(config),
         metrics = Metrics.attach(service),
         {:ok, listener} <- Ingress.open(config, gate, metrics, index) do
      if index, do: schedule_probe()

      {:ok,
       %{
         identities: Identities.attach(service, pool.leases, clock),
         clock: clock,
         config: config,
         pool: pool,
         path: path,
         gate: gate,
         core: if(type == "dhcpv4", do: V4, else: V6),
         owner: hd(Process.get(:"$ancestors")),
         listener: listener,
         metrics: metrics,
         link_error: nil,
         candidate: :unknown
       }}
    else
      false -> {:stop, :missing_dhcp_gate}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:update, config}, _, state) do
    result =
      if Map.delete(state.config, :pool) == config, do: :ok, else: {:error, :requires_quiesce}

    {:reply, result, state}
  end

  def handle_call(:leases, _, state) do
    if serving?(state),
      do: {:reply, {:ok, state.pool.leases}, state},
      else: {:reply, {:error, :not_running}, state}
  end

  def handle_call(:status, _, state) do
    current = now()
    trusted = clock_valid?(state)

    error =
      cond do
        not trusted ->
          :dhcp_clock_changed

        state.link_error != nil ->
          state.link_error

        Abyss.Endpoint.local_endpoint(state.listener.pid) != {:ok, state.listener.address} ->
          :dhcp_listener_failed

        true ->
          nil
      end

    ready = is_nil(error) and Ingress.authorized?(state.gate, self())
    pool = if trusted, do: Pool.prune(state.pool, current), else: state.pool

    status =
      %{
        prepared: is_nil(error),
        ready: ready,
        operational: ready,
        error: error,
        loaded_resources: [],
        owned_pids: owned(state),
        leases: map_size(pool.leases),
        offers: map_size(pool.offers),
        declined: map_size(pool.declined)
      }
      |> Map.merge(Pool.availability(pool, state.config))
      |> Map.merge(Metrics.snapshot(state.metrics))

    {:reply, status, %{state | pool: pool}}
  end

  def handle_call({:packet, token, peer, bytes}, _, state) do
    current = now()

    with true <- serving?(state) and state.listener.token == token,
         {:ok, next, reply} <- state.core.handle(bytes, peer, state.config, state.pool, current),
         :ok <- Store.commit(state.path, state.pool, next, current) do
      Identities.commit(state.identities, state.pool.leases, next.leases)
      {:reply, reply, %{state | pool: next}}
    else
      {:error, reason} ->
        # A rename may have succeeded before a failed sync. Discard our
        # in-memory view and force repair to read the durable state again.
        Metrics.persistence_error(state.metrics)
        {:stop, reason, :drop, state}

      _ ->
        {:reply, :drop, state}
    end
  end

  defp serving?(state) do
    is_nil(state.link_error) and Ingress.authorized?(state.gate, self()) and clock_valid?(state)
  end

  @impl true
  def handle_info(:check_interface, state) do
    next = probe(state, Ingress.interface(state.config))
    schedule_probe()
    {:noreply, next}
  end

  def handle_info({:EXIT, pid, reason}, %{owner: pid} = state),
    do: {:stop, {:dependency_exit, reason}, state}

  def handle_info({:EXIT, pid, reason}, %{listener: %{pid: pid, index: nil}} = state),
    do: {:stop, {:dependency_exit, reason}, state}

  def handle_info({:EXIT, pid, _}, %{listener: %{pid: pid}} = state),
    do: {:noreply, suspend(state, :dhcp_listener_failed, :unknown)}

  def handle_info(_, state), do: {:noreply, state}

  defp schedule_probe, do: Process.send_after(self(), :check_interface, @probe_ms)

  # A wildcard UDP socket may still appear bound after the link disappears.
  # Revoke its token first. Wait for two matching probes before rebinding so
  # the old queue can drain and a flapping link cannot repeatedly start UDP.
  defp probe(%{link_error: nil, listener: %{index: index}} = state, {:ok, index}), do: state

  defp probe(%{candidate: index} = state, {:ok, index}) do
    :ok = Ingress.close(state.listener)

    case Ingress.open(state.config, state.gate, state.metrics, index) do
      {:ok, listener} ->
        next = %{state | listener: listener, candidate: :unknown, link_error: nil}
        send(state.owner, {:dhcp_rebound, self(), owned(next)})
        next

      {:error, reason} ->
        %{state | listener: nil, candidate: :unknown, link_error: reason}
    end
  end

  defp probe(state, {:ok, index}), do: suspend(state, :dhcp_interface_unavailable, index)
  defp probe(state, {:error, reason}), do: suspend(state, reason, :unknown)

  defp suspend(state, reason, candidate) do
    if state.listener, do: Ingress.suspend(state.listener)
    %{state | link_error: reason, candidate: candidate}
  end

  defp owned(%{listener: nil}), do: [self()]
  defp owned(state), do: [self() | state.listener.owned]

  @impl true
  def terminate(_, state), do: Ingress.close(state.listener)

  @impl true
  def format_status(status),
    do:
      status
      |> Map.replace(:state, :redacted)
      |> Map.replace(:message, :redacted)
      |> Map.replace(:log, [])

  # Never expire addresses on a large wall-clock step. Keep the original
  # state available until the clock is corrected, including across status calls.
  defp clock_valid?(state), do: abs(:erlang.time_offset(:second) - state.clock) <= 5

  defp now, do: System.system_time(:second)
end
