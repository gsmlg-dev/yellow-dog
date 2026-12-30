defmodule YellowDog.Worker.Dhcp.Ingress do
  @moduledoc false
  @behaviour Abyss.DatagramHandler
  alias Abyss.Transport.UDP.{Broadcast, Unicast}

  @servers {0xFF02, 0, 0, 0, 0, 0, 1, 2}

  def open(config, gate) do
    {:ok, ip} = :inet.parse_strict_address(String.to_charlist(config["listen_address"]))
    port = config["port"]

    with {:ok, binding, index} <- interface(config) do
      {transport, opts} = transport(ip, index)
      handler = %{owner: self(), gate: gate, port: config["client_port"], index: index, ip: ip}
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
             runtime_options: [max_key_queue: 64]
           ) do
        {:ok, pid} -> await_binding(pid, {ip, port}, 50)
        {:error, _} -> {:error, :dhcp_listener_failed}
      end
    end
  end

  # Local, high-port tests must never broadcast or join a LAN group.
  defp interface(%{"interface" => name}) when name in ["lo", "lo0"], do: {:ok, [], nil}

  defp interface(config) do
    name = String.to_charlist(config["interface"])

    with {:unix, :linux} <- :os.type(),
         {:ok, index} <- :net.if_name2index(name),
         {:ok, interfaces} <- :inet.getifaddrs(),
         {_, properties} <- List.keyfind(interfaces, name, 0),
         {:ok, server} <- :inet.parse_strict_address(String.to_charlist(config["server_id"])),
         true <- :up in properties[:flags] and server in Keyword.get_values(properties, :addr) do
      {:ok, [bind_to_device: config["interface"]], index}
    else
      _ -> {:error, :dhcp_interface_unavailable}
    end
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
        {:ok, pid, address}

      attempts > 0 and Process.alive?(pid) ->
        Process.sleep(20)
        await_binding(pid, address, attempts - 1)

      true ->
        if Process.alive?(pid), do: Abyss.Endpoint.stop(pid, 1_000)
        {:error, :dhcp_listener_failed}
    end
  end

  def authorized?(gate, pid) do
    :ets.member(gate, pid)
  rescue
    ArgumentError -> false
  end

  @impl true
  def init(opts, _), do: {:ok, Keyword.fetch!(opts, :handler)}

  @impl true
  def handle_datagram(
        %Abyss.Datagram{peer: %{addr: ip, port: port} = peer, payload: bytes},
        %{port: port} = state
      ) do
    with true <- authorized?(state.gate, state.owner),
         {addr, reply} <- GenServer.call(state.owner, {:packet, ip, bytes}, 5_000),
         true <- authorized?(state.gate, state.owner) do
      {:ok, state, [{:send, destination(peer, addr, state), reply}]}
    else
      _ -> {:ok, state, []}
    end
  catch
    :exit, _ -> {:ok, state, []}
  end

  def handle_datagram(_, state), do: {:ok, state, []}

  defp destination(peer, _, %{index: nil, ip: loopback}), do: %{peer | addr: loopback}

  defp destination(%{family: :inet6} = peer, addr, state) when elem(addr, 0) in 0xFE80..0xFEBF,
    do: Map.merge(peer, %{addr: addr, scope_id: state.index, flowinfo: 0})

  defp destination(peer, addr, _), do: %{peer | addr: addr}
end
