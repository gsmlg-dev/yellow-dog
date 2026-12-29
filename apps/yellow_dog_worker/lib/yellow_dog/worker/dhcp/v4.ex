defmodule YellowDog.Worker.Dhcp.V4 do
  @moduledoc """
  Pure DHCPv4 transitions for a single directly attached Ethernet subnet.

  The shell supplies validated configuration, the source IP, lease state and
  time in seconds. It must commit a successful transition before transmitting
  the response. Relays and overloaded options are outside this profile.
  """

  import Bitwise
  import DHCPv4.IpUtil, only: [ip_to_binary: 1, binary_to_ip: 1]
  alias DHCPv4.Message
  alias DHCPv4.Message.Option
  alias YellowDog.Worker.Dhcp.Pool

  @zero {0, 0, 0, 0}
  @broadcast {255, 255, 255, 255}

  @spec handle(binary(), :inet.ip4_address(), map(), map(), integer()) ::
          :drop | {:ok, map(), :none | {:inet.ip4_address(), binary()}}
  def handle(packet, peer, config, state, now) do
    with {:ok, request} <- Message.decode(packet),
         %Message{op: 1, htype: 1, hlen: 6, hops: 0, yiaddr: @zero, siaddr: @zero, giaddr: @zero} <-
           request,
         true <- direct?(request.ciaddr, peer, config),
         <<first, _::40>> = mac when (first &&& 1) == 0 and mac != <<0::48>> <-
           binary_part(request.chaddr, 0, 6),
         opts = Map.new(request.options, &{&1.type, &1.value}),
         false <- Map.has_key?(opts, 82) do
      ctx = %{
        request: request,
        config: config,
        server: address(config["server_id"]),
        # A long option can be a slice of the complete UDP datagram.
        key: {opts[61] && :binary.copy(opts[61]), mac},
        now: now
      }

      dispatch({opts[53], request.ciaddr, ip(opts[50]), ip(opts[54])}, ctx, state)
    else
      _ -> :drop
    end
  end

  defp direct?(@zero, @zero, _config), do: true
  defp direct?(@zero, {127, 0, 0, 1}, %{"listen_address" => "127.0.0.1"}), do: true

  defp direct?(ciaddr, peer, config) do
    ciaddr in [@zero, peer] and :inet.is_ipv4_address(peer) and
      elem(peer, 0) in 1..223 and Pool.on_link?(config, peer)
  end

  defp dispatch({<<1>>, @zero, hint, nil}, ctx, state) do
    case Pool.offer(state, ctx.config, ctx.key, hint, ctx.request.xid, ctx.now) do
      {:ok, next, ip} -> reply(ctx, next, 2, ip)
      {:error, _} -> :drop
    end
  end

  # SELECTING. Choosing another server releases only the matching pending offer.
  defp dispatch({<<3>>, @zero, requested, server}, ctx, state)
       when requested != nil and server != nil do
    if server == ctx.server do
      bind(ctx, state, requested, :select)
    else
      {:ok, Pool.cancel(state, ctx.key, ctx.request.xid), :none}
    end
  end

  defp dispatch({<<3>>, @zero, requested, nil}, ctx, state) when requested != nil,
    do: bind(ctx, state, requested, :reboot)

  # RENEWING and REBINDING share the same wire fields and ownership checks.
  defp dispatch({<<3>>, client, nil, nil}, ctx, state) when client != @zero,
    do: bind(ctx, state, client, :renew)

  defp dispatch({<<4>>, @zero, ip, server}, %{server: server} = ctx, state) when ip != nil,
    do: {:ok, Pool.decline(state, ctx.key, ip, ctx.now), :none}

  defp dispatch({<<7>>, client, nil, server}, %{server: server} = ctx, state)
       when client != @zero,
       do: {:ok, Pool.release(state, ctx.key, client, ctx.now), :none}

  defp dispatch({<<8>>, client, nil, nil}, ctx, state) when client != @zero,
    do: reply(ctx, state, 5, @zero)

  defp dispatch(_, _, _), do: :drop

  defp bind(ctx, state, ip, mode) do
    case Pool.bind(state, ctx.config, ctx.key, ip, ctx.request.xid, mode, ctx.now) do
      {:ok, next, ip} ->
        reply(ctx, next, 5, ip)

      {:error, :unknown} when mode != :select ->
        # Unknown on-link bindings may belong to a different DHCP server.
        if Pool.on_link?(ctx.config, ip), do: :drop, else: reply(ctx, state, 6, @zero)

      {:error, _} ->
        reply(ctx, state, 6, @zero)
    end
  end

  defp reply(ctx, state, type, yiaddr) do
    request = ctx.request
    {id, _mac} = ctx.key
    ciaddr = if type == 5, do: request.ciaddr, else: @zero

    options =
      [option(53, <<type>>), option(54, ip_to_binary(ctx.server))] ++
        optional(61, id) ++ parameters(type, yiaddr, ctx, state)

    message = %{
      Message.new()
      | op: 2,
        htype: 1,
        hlen: 6,
        xid: request.xid,
        flags: request.flags &&& 0x8000,
        chaddr: request.chaddr,
        ciaddr: ciaddr,
        yiaddr: yiaddr,
        options: options
    }

    # A UDP socket cannot deliver an L2 unicast before address configuration.
    # Use the RFC 2131 §4.1 broadcast fallback, also required for direct NAKs.
    dest = if ciaddr == @zero, do: @broadcast, else: ciaddr
    encoded = DHCP.Parameter.to_iodata(message)
    padding = max(0, 300 - byte_size(encoded))
    {:ok, state, {dest, <<encoded::binary, 0::size(padding)-unit(8)>>}}
  end

  defp parameters(6, _, _, _), do: []

  defp parameters(type, yiaddr, ctx, state) do
    config = ctx.config
    [_, prefix] = String.split(config["subnet"], "/")
    mask = 0xFFFFFFFF <<< (32 - String.to_integer(prefix))
    router = config["router"] && ip_to_binary(address(config["router"]))
    dns = for server <- config["dns_servers"], into: <<>>, do: ip_to_binary(address(server))

    # T1/T2 use the RFC defaults. Keeping them implicit leaves room for a
    # 255-byte echoed client ID, even for minimum-size DHCP clients.
    lease =
      case {type, yiaddr} do
        {5, @zero} -> []
        {5, ip} -> [option(51, <<state.leases[ip].until - ctx.now::32>>)]
        {2, _} -> [option(51, <<config["lease_time"]::32>>)]
      end

    lease ++ [option(1, <<mask::32>>)] ++ optional(3, router) ++ optional(6, dns)
  end

  defp option(code, value), do: Option.new(code, byte_size(value), value)
  defp optional(_, value) when value in [nil, <<>>], do: []
  defp optional(code, value), do: [option(code, value)]

  defp ip(nil), do: nil
  defp ip(value), do: binary_to_ip(value)

  defp address(string) do
    {:ok, address} = :inet.parse_ipv4strict_address(String.to_charlist(string))
    address
  end
end
