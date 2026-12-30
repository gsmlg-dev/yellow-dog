defmodule YellowDog.Worker.Dhcp.V6 do
  @moduledoc """
  Pure DHCPv6 transitions for one directly attached subnet.

  Each {client DUID, IAID} has at most one non-temporary address. Solicit
  reserves an offer, Request commits a lease, and Renew/Rebind only extend
  existing bindings. The shell owns time, persistence and delivery to the
  original client on the receiving interface.
  """

  alias DHCPv6.Direct
  alias DHCPv6.Message.Option
  alias YellowDog.Worker.Dhcp.Pool

  @success 0
  @no_addrs 2
  @no_binding 3
  @not_on_link 4
  @loopback {0, 0, 0, 0, 0, 0, 0, 1}

  @spec handle(binary(), :inet.ip6_address(), map(), map(), integer()) ::
          :drop | {:ok, map(), {:inet.ip6_address(), binary()}}
  def handle(packet, peer, config, state, now) do
    with true <- direct_peer?(peer, config),
         {:ok, request} <- Direct.decode(packet, state.duid) do
      {options, next} = dispatch(request, config, state, now)
      {:ok, next, {peer, Direct.response(request, state.duid, options)}}
    else
      _ -> :drop
    end
  end

  defp direct_peer?(peer, %{"server_id" => "::1"}), do: peer == @loopback
  defp direct_peer?(@loopback, _), do: false
  defp direct_peer?({0, 0, 0, 0, 0, 0, 0, 0}, _), do: false
  defp direct_peer?({0, 0, 0, 0, 0, 0xFFFF, _, _}, _), do: false

  defp direct_peer?(peer, config) do
    :inet.is_ipv6_address(peer) and elem(peer, 0) < 0xFF00 and
      (elem(peer, 0) in 0xFE80..0xFEBF or Pool.on_link?(config, peer))
  end

  defp dispatch(%{msg_type: 11}, config, state, _now), do: {dns(config), state}

  defp dispatch(%{msg_type: 4, ias: ias}, config, state, _now) do
    # Confirm tests the link, independently of pool membership or ownership.
    valid = Enum.all?(ias, fn {_, ips} -> Enum.all?(ips, &Pool.on_link?(config, &1)) end)
    {[Direct.status(if(valid, do: @success, else: @not_on_link))], state}
  end

  defp dispatch(%{msg_type: type} = request, _config, state, now) when type in [8, 9] do
    {errors, next} =
      Enum.map_reduce(request.ias, state, fn {iaid, ips}, acc ->
        key = {request.client_id, iaid}

        case owned(ips, acc.leases, key, now) do
          nil ->
            {Direct.ia_na(iaid, 0, 0, [Direct.status(@no_binding)]), acc}

          ip when type == 8 ->
            {nil, Pool.release(acc, key, ip, now)}

          ip ->
            {nil, Pool.decline(acc, key, ip, now)}
        end
      end)

    {[Direct.status(@success) | Enum.reject(errors, &is_nil/1)], next}
  end

  defp dispatch(request, config, state, now) do
    ctx = %{config: config, now: now, xid: request.transaction_id, type: request.msg_type}

    {results, next} =
      Enum.map_reduce(request.ias, state, fn {iaid, ips}, acc ->
        allocate(ctx, acc, {request.client_id, iaid}, ips)
      end)

    # RFC 9915 §18.3 requires the same T1/T2 across applicable IAs.
    lifetimes = for {_, preferred, _} <- results, preferred != nil, do: preferred
    shortest = Enum.min(lifetimes, fn -> 0 end)
    t1 = div(shortest, 2)
    t2 = div(shortest * 4, 5)
    options = for {iaid, _, nested} <- results, do: Direct.ia_na(iaid, t1, t2, nested)
    {options ++ dns(config), next}
  end

  defp allocate(ctx, state, {_, iaid} = key, ips) do
    case assign(ctx, state, key, ips) do
      {:ok, next, ip} ->
        {preferred, valid} = lifetimes(ctx, next, ip)
        stale = if ctx.type in [5, 6], do: ips -- [ip], else: []
        options = [Direct.iaaddr(ip, preferred, valid) | expired(stale)]
        {{iaid, preferred, options}, next}

      {:error, :off_link} ->
        failure(state, iaid, [Direct.status(@not_on_link)])

      {:error, _} when ctx.type in [1, 3] ->
        failure(state, iaid, [Direct.status(@no_addrs)])

      {:error, _} ->
        stale = Enum.reject(ips, &Pool.on_link?(ctx.config, &1))
        failure(state, iaid, [Direct.status(@no_binding, "No binding") | expired(stale)])
    end
  end

  defp failure(state, iaid, options),
    do: {{iaid, nil, options}, state}

  defp assign(%{type: 1} = ctx, state, key, ips) do
    Pool.offer(state, ctx.config, key, List.first(ips), ctx.xid, ctx.now)
  end

  defp assign(%{type: 3} = ctx, state, key, ips) do
    if Enum.all?(ips, &Pool.on_link?(ctx.config, &1)) do
      ip =
        owned(ips, state.leases, key, ctx.now) ||
          owned(ips, state.offers, key, ctx.now) || List.first(ips)

      Pool.bind(state, ctx.config, key, ip, ctx.xid, :request, ctx.now)
    else
      {:error, :off_link}
    end
  end

  defp assign(ctx, state, key, ips) do
    mode = if ctx.type == 5, do: :renew, else: :rebind
    ip = owned(ips, state.leases, key, ctx.now)

    if ip || ips == [] do
      Pool.bind(state, ctx.config, key, ip, ctx.xid, mode, ctx.now)
    else
      {:error, :unknown}
    end
  end

  defp owned(ips, entries, key, now) do
    Enum.find(ips, fn ip ->
      match?(%{key: ^key, until: expiry} when expiry > now, entries[ip])
    end)
  end

  defp expired(ips), do: Enum.map(ips, &Direct.iaaddr(&1, 0, 0))

  defp lifetimes(%{type: 1, config: config}, _, _),
    do: {config["preferred_lifetime"], config["lease_time"]}

  defp lifetimes(ctx, state, ip) do
    # Retransmissions must not promise more time than the durable binding.
    valid = min(ctx.config["lease_time"], state.leases[ip].until - ctx.now)
    elapsed = ctx.config["lease_time"] - valid
    {max(0, ctx.config["preferred_lifetime"] - elapsed), valid}
  end

  defp dns(config) do
    servers =
      for server <- config["dns_servers"] do
        {:ok, ip} = :inet.parse_ipv6strict_address(String.to_charlist(server))
        ip
      end

    [Option.dns_servers(servers)]
  end
end
