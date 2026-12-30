defmodule YellowDog.Worker.Dhcp do
  @moduledoc """
  One local single-writer process per family. A bound endpoint is prepared,
  but only the manager can grant it permission to serve after plan commit.
  """
  use GenServer
  alias YellowDog.Worker.Dhcp.{Identities, Ingress, Pool, Store, V4, V6}
  alias YellowDog.Worker.OwnedShutdown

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
         {:ok, endpoint, address} <- Ingress.open(config, gate) do
      {:ok,
       %{
         identities: Identities.attach(service, pool.leases, clock),
         clock: clock,
         config: config,
         pool: pool,
         path: path,
         gate: gate,
         core: if(type == "dhcpv4", do: V4, else: V6),
         endpoint: endpoint,
         owner: hd(Process.get(:"$ancestors")),
         owned: OwnedShutdown.tree(endpoint),
         address: address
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
    if Ingress.authorized?(state.gate, self()) and clock_valid?(state),
      do: {:reply, {:ok, state.pool.leases}, state},
      else: {:reply, {:error, :not_running}, state}
  end

  def handle_call(:status, _, state) do
    current = now()
    trusted = clock_valid?(state)
    prepared = trusted and Abyss.Endpoint.local_endpoint(state.endpoint) == {:ok, state.address}
    ready = prepared and Ingress.authorized?(state.gate, self())
    pool = if trusted, do: Pool.prune(state.pool, current), else: state.pool

    {:reply,
     %{
       prepared: prepared,
       ready: ready,
       operational: ready,
       error: if(trusted, do: nil, else: :dhcp_clock_changed),
       loaded_resources: [],
       owned_pids: [self() | state.owned],
       leases: map_size(pool.leases),
       offers: map_size(pool.offers),
       declined: map_size(pool.declined)
     }, %{state | pool: pool}}
  end

  def handle_call({:packet, peer, bytes}, _, state) do
    current = now()

    with true <- Ingress.authorized?(state.gate, self()) and clock_valid?(state),
         {:ok, next, reply} <- state.core.handle(bytes, peer, state.config, state.pool, current),
         :ok <- Store.commit(state.path, state.pool, next, current) do
      Identities.commit(state.identities, state.pool.leases, next.leases)
      {:reply, reply, %{state | pool: next}}
    else
      {:error, reason} ->
        # A rename may have succeeded before a failed sync. Discard our
        # in-memory view and force repair to read the durable state again.
        {:stop, reason, :none, state}

      _ ->
        {:reply, :none, state}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, state) when pid in [state.owner, state.endpoint],
    do: {:stop, {:dependency_exit, reason}, state}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state), do: OwnedShutdown.stop(state.endpoint, state.owned)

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
