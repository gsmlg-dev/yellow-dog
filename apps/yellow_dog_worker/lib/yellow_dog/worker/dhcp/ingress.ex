defmodule YellowDog.Worker.Dhcp.Ingress do
  @moduledoc false
  @behaviour Abyss.DatagramHandler
  alias Abyss.Transport.UDP.{Broadcast, Unicast}
  alias YellowDog.Worker.Dhcp.Metrics
  alias YellowDog.Worker.OwnedShutdown

  @writer_timeout 5_000
  @servers {0xFF02, 0, 0, 0, 0, 0, 1, 2}

  def open(config, gate, metrics, index) do
    {:ok, ip} = :inet.parse_strict_address(String.to_charlist(config["listen_address"]))
    port = config["port"]
    {transport, opts} = transport(ip, index)
    token = :atomics.new(1, [])

    handler = %{
      owner: self(),
      gate: gate,
      token: token,
      metrics: metrics,
      port: config["client_port"],
      index: index,
      ip: ip
    }

    binding = if index, do: [bind_to_device: config["interface"]], else: []
    options = opts ++ binding ++ [ip: ip, reuseaddr: false, reuseport: false]

    case Abyss.Endpoint.start_link(
           transport_module: transport,
           port: port,
           transport_options: options,
           datagram_handler: __MODULE__,
           handler_options: [handler: handler],
           execution: :endpoint,
           num_listeners: 1,
           max_packet_size: 4096,
           # An expired Abyss callback retires the endpoint worker and its
           # queued packets. Let the bounded writer call finish first.
           runtime_options: [
             max_key_queue: 64,
             callback_timeout: @writer_timeout + 500,
             send_timeout: 1_000
           ]
         ) do
      {:ok, pid} ->
        with :ok <- await_binding(pid, {ip, port}, 50),
             {:ok, ^index} <- interface(config) do
          :atomics.put(token, 1, 1)

          {:ok,
           %{
             pid: pid,
             address: {ip, port},
             index: index,
             token: token,
             owned: OwnedShutdown.tree(pid)
           }}
        else
          failure ->
            OwnedShutdown.stop(pid)

            if match?({:error, _}, failure),
              do: failure,
              else: {:error, :dhcp_interface_unavailable}
        end

      {:error, _} ->
        {:error, :dhcp_listener_failed}
    end
  end

  # Local, high-port tests must never broadcast or join a LAN group.
  def interface(%{"interface" => name}) when name in ["lo", "lo0"], do: {:ok, nil}

  def interface(config) do
    name = String.to_charlist(config["interface"])

    with {:unix, :linux} <- :os.type(),
         {:ok, index} <- :net.if_name2index(name),
         {:ok, interfaces} <- :inet.getifaddrs(),
         {_, properties} <- List.keyfind(interfaces, name, 0),
         {:ok, server} <- :inet.parse_strict_address(String.to_charlist(config["server_id"])),
         true <- usable?(properties, server) do
      {:ok, index}
    else
      _ -> {:error, :dhcp_interface_unavailable}
    end
  end

  def usable?(properties, server) do
    flags = Keyword.get(properties, :flags, [])
    addresses = Keyword.get_values(properties, :addr)

    :up in flags and :running in flags and server in addresses and
      (tuple_size(server) == 4 or
         Enum.any?(addresses, &(tuple_size(&1) == 8 and elem(&1, 0) in 0xFE80..0xFEBF)))
  end

  defp transport(ip, _) when tuple_size(ip) == 4, do: {Broadcast, []}

  defp transport(_, index) do
    group = if index, do: [add_membership: {@servers, index}], else: []
    # Abyss uses an inet port for destinations with an IPv6 scope ID.
    {Unicast, [{:inet_backend, :inet}, :inet6, {:ipv6_v6only, true} | group]}
  end

  defp await_binding(pid, address, attempts) do
    cond do
      Abyss.Endpoint.local_endpoint(pid) == {:ok, address} ->
        :ok

      attempts > 0 and Process.alive?(pid) ->
        Process.sleep(20)
        await_binding(pid, address, attempts - 1)

      true ->
        {:error, :dhcp_listener_failed}
    end
  end

  def authorized?(gate, pid) do
    :ets.member(gate, pid)
  rescue
    ArgumentError -> false
  end

  # A listener's token is never re-enabled after a link failure. In-flight
  # packets from an old interface must not be dispatched by a new binding.
  def suspend(listener), do: :atomics.put(listener.token, 1, 0)

  def close(nil), do: :ok

  def close(listener) do
    suspend(listener)
    OwnedShutdown.stop(listener.pid, listener.owned)
  end

  defp enabled?(state) do
    :atomics.get(state.token, 1) == 1 and authorized?(state.gate, state.owner)
  end

  @impl true
  def init(opts, _), do: {:ok, Keyword.fetch!(opts, :handler)}

  @impl true
  def handle_datagram(datagram, state) do
    started = System.monotonic_time(:microsecond)
    result = dispatch(datagram, state)
    Metrics.observe(state.metrics, result, started)

    case result do
      {addr, reply} -> {:ok, state, [{:send, destination(datagram.peer, addr, state), reply}]}
      _ -> {:ok, state, []}
    end
  end

  defp dispatch(
         %Abyss.Datagram{peer: %{addr: ip, port: port}, payload: bytes},
         %{port: port} = state
       ) do
    with true <- enabled?(state),
         reply <- GenServer.call(state.owner, {:packet, state.token, ip, bytes}, @writer_timeout),
         true <- enabled?(state) do
      reply
    else
      _ -> :drop
    end
  catch
    :exit, _ -> :drop
  end

  defp dispatch(_, _), do: :drop

  defp destination(peer, _, %{index: nil, ip: loopback}), do: %{peer | addr: loopback}

  defp destination(%{family: :inet6} = peer, addr, state) when elem(addr, 0) in 0xFE80..0xFEBF,
    do: Map.merge(peer, %{addr: addr, scope_id: state.index, flowinfo: 0})

  defp destination(peer, addr, _), do: %{peer | addr: addr}
end
