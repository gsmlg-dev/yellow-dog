defmodule YellowDog.Worker.Dhcp.V6Test do
  use ExUnit.Case, async: true

  alias DHCPv6.{Direct, IpUtil, Message}
  alias DHCPv6.Message.Option
  alias YellowDog.Worker.Dhcp.{Pool, V6}

  @server <<4::16, 1::128>>
  @client <<4::16, 2::128>>
  @other <<4::16, 3::128>>
  @peer {0xFE80, 0, 0, 0, 0, 0, 0, 7}
  @first {0xFD00, 0, 0, 0, 0, 0, 0, 0x10}
  @second {0xFD00, 0, 0, 0, 0, 0, 0, 0x11}
  @foreign {0xFD01, 0, 0, 0, 0, 0, 0, 1}
  @config %{
    "server_id" => "fd00::1",
    "subnet" => "fd00::/64",
    "range_start" => "fd00::10",
    "range_end" => "fd00::11",
    "dns_servers" => ["fd00::1"],
    "lease_time" => 3600,
    "preferred_lifetime" => 1800,
    "reservations" => [],
    "excluded" => []
  }

  test "Solicit is tentative, Request binds despite a new XID, retries preserve expiry" do
    {offer, ad} = exchange(1, [ia(42, [@first])], Pool.new(@server), 100)
    assert ad.msg_type == 2
    assert offer.leases == %{}
    assert offer.offers[@first].key == {@client, 42}
    assert offer.offers[@first].xid == <<100::24>>
    assert options(ad, 3) == [binding(42, @first, 1800, 3600)]
    assert options(ad, 23) == [<<0xFD00::16, 1::112>>]

    {bound, reply} = exchange(3, [ia(42)], offer, 102)
    assert bound.offers == %{}
    assert bound.leases[@first].key == {@client, 42}
    assert bound.leases[@first].xid == <<102::24>>
    assert bound.leases[@first].until == 3702
    assert options(reply, 3) == [binding(42, @first, 1800, 3600)]

    {retry, again} = exchange(3, [ia(42, [@first])], bound, 112, xid: 102)
    assert retry.leases == bound.leases
    assert options(again, 3) == [binding(42, @first, 1790, 3590)]
  end

  test "Renew and Rebind extend only active, matching DUID + IAID bindings" do
    {bound, _} = exchange(3, [ia(42, [@first])], Pool.new(@server), 100)

    for type <- [5, 6],
        {client, iaid, ip} <- [{@other, 42, @first}, {@client, 7, @first}, {@client, 42, @second}] do
      {same, reply} = exchange(type, [ia(iaid, [ip])], bound, 200, client: client)
      assert same.leases == bound.leases
      assert status(reply, iaid) == 3
    end

    {renewed, reply} = exchange(5, [ia(42, [@first])], bound, 200)
    assert renewed.leases[@first].until == 3800
    assert options(reply, 3) == [binding(42, @first, 1800, 3600)]
    {rebound, _} = exchange(6, [ia(42, [@first])], renewed, 300)
    assert rebound.leases[@first].until == 3900
    {_, expired} = exchange(5, [ia(42, [@first])], rebound, 3900)
    assert status(expired, 42) == 3
  end

  test "Release and Decline require an active binding and only Decline quarantines" do
    {offer, _} = exchange(1, [ia(42, [@first])], Pool.new(@server), 100)
    {same, _} = exchange(9, [ia(42, [@first])], offer, 101)
    assert same == offer

    {bound, _} = exchange(3, [ia(42, [@first])], offer, 102)

    for type <- [8, 9] do
      {same, error} = exchange(type, [ia(42, [@first])], bound, 103, client: @other)
      assert same == bound
      assert status(error, 42) == 3
      {same, _} = exchange(type, [ia(42, [@second])], bound, 103)
      assert same == bound
      {next, ok} = exchange(type, [ia(42, [@first])], bound, 104)
      assert options(ok, 13) == [<<0::16>>]
      assert options(ok, 3) == []
      assert next.leases == %{}
      assert Map.has_key?(next.declined, @first) == (type == 9)
      {other, _} = exchange(1, [ia(7, [@first])], next, 105, client: @other)
      assert Map.has_key?(other.offers, @first) == (type == 8)
    end
  end

  test "Confirm tests all prefixes, not whether an address is in the pool" do
    state = Pool.new(@server)
    outside_pool = put_elem(@first, 7, 0x30)
    {^state, ok} = exchange(4, [ia(9, [outside_pool])], state, 100)
    assert options(ok, 13) == [<<0::16>>]
    {^state, error} = exchange(4, [ia(42, [@first, @foreign])], state, 101)
    assert options(error, 13) == [<<4::16>>]
    {^state, reply} = exchange(3, [ia(42, [@first, @foreign])], state, 102)
    assert status(reply, 42) == 4
  end

  test "a hold expires at 60 seconds and a declined address at 600 seconds" do
    config = %{@config | "excluded" => ["fd00::11"]}
    other = [config: config, client: @other]
    {offer, _} = exchange(1, [ia(1)], Pool.new(@server), 100, config: config)
    assert offer.offers[@first].until == 160
    {^offer, busy} = exchange(1, [ia(2)], offer, 159, other)
    assert status(busy, 2) == 2

    {bound, _} = exchange(3, [ia(2)], offer, 160, other)
    assert bound.leases[@first].key == {@other, 2}
    {declined, _} = exchange(9, [ia(2, [@first])], bound, 200, other)
    assert declined.declined[@first] == 800
    {^declined, busy} = exchange(3, [ia(1)], declined, 799, config: config)
    assert status(busy, 1) == 2
    {bound, _} = exchange(3, [ia(1)], declined, 800, config: config)
    assert bound.leases[@first].key == {@client, 1}
    assert bound.declined == %{}
  end

  test "Rebind deprecates stale addresses without extending another client's lease" do
    {one, _} = exchange(3, [ia(1, [@first])], Pool.new(@server), 100)
    {both, _} = exchange(3, [ia(1, [@second])], one, 110, client: @other)
    {renewed, reply} = exchange(6, [ia(1, [@foreign, @first, @second])], both, 120)
    assert renewed.leases[@first].until == 3720
    assert renewed.leases[@second] == both.leases[@second]

    [ia] = options(reply, 3)

    assert ia ==
             binding(1, @first, 1800, 3600) <>
               Option.to_iodata(Direct.iaaddr(@foreign, 0, 0)) <>
               Option.to_iodata(Direct.iaaddr(@second, 0, 0))
  end

  test "reservation belongs to a specific IAID and pool exhaustion is per IA" do
    reservation = %{
      "duid" => Base.encode16(@client, case: :lower),
      "iaid" => 42,
      "ip" => "fd00::10"
    }

    config = %{@config | "reservations" => [reservation]}
    {bound, reply} = exchange(3, [ia(8), ia(42), ia(99)], Pool.new(@server), 100, config: config)
    assert bound.leases[@first].key == {@client, 42}
    assert bound.leases[@second].key == {@client, 8}
    assert map_size(bound.leases) == 2
    assert status(reply, 99) == 2
    assert Enum.all?(options(reply, 3), &match?(<<_::32, 900::32, 1440::32, _::binary>>, &1))
  end

  test "stateless Information-request answers directly without an IA or a client ID" do
    state = Pool.new(@server)
    packet = wire(11, 0, [Option.new(6, <<23::16>>)])
    assert {:ok, ^state, {@peer, response}} = V6.handle(packet, @peer, @config, state, 100)
    assert {:ok, %Message{msg_type: 7} = reply} = Message.from_iodata(response)
    assert options(reply, 1) == []
    assert options(reply, 2) == [@server]
    assert options(reply, 23) == [<<0xFD00::16, 1::112>>]

    loopback = {0, 0, 0, 0, 0, 0, 0, 1}
    local = %{@config | "server_id" => "::1"}
    assert {:ok, ^state, {@first, ^response}} = V6.handle(packet, @first, @config, state, 100)
    assert {:ok, ^state, {^loopback, ^response}} = V6.handle(packet, loopback, local, state, 100)
    assert :drop = V6.handle(packet, loopback, @config, state, 100)
    assert :drop = V6.handle(packet, @peer, local, state, 100)
  end

  test "bad peer, wrong server and malformed second IA all fail before allocation" do
    state = Pool.new(@server)
    packet = wire(1, 10, [Option.new(1, @client), ia(42)])

    for peer <- [
          @foreign,
          {127, 0, 0, 1},
          {0, 0, 0, 0, 0, 0, 0, 0},
          {0xFF02, 0, 0, 0, 0, 0, 1, 2}
        ] do
      assert :drop = V6.handle(packet, peer, @config, state, 100)
    end

    wrong = wire(3, 11, [Option.new(1, @client), Option.new(2, @other), ia(42)])
    assert :drop = V6.handle(wrong, @peer, @config, state, 100)
    assert :drop = V6.handle(packet <> <<3::16, 1::16, 0>>, @peer, @config, state, 100)
  end

  defp exchange(type, ias, state, now, opts \\ []) do
    client = Keyword.get(opts, :client, @client)
    config = Keyword.get(opts, :config, @config)
    xid = Keyword.get(opts, :xid, now)
    server = if type in [3, 5, 8, 9], do: [Option.new(2, @server)], else: []
    packet = wire(type, xid, [Option.new(1, client) | server] ++ ias)
    assert {:ok, next, {@peer, response}} = V6.handle(packet, @peer, config, state, now)
    assert {:ok, reply} = Message.from_iodata(response)
    assert reply.msg_type == if(type == 1, do: 2, else: 7)
    assert reply.transaction_id == <<xid::24>>
    assert options(reply, 1) == [client]
    assert options(reply, 2) == [@server]
    {next, reply}
  end

  defp wire(type, xid, options) do
    Message.to_iodata(%Message{msg_type: type, transaction_id: <<xid::24>>, options: options})
  end

  defp ia(iaid, ips \\ []), do: Direct.ia_na(iaid, 0, 0, Enum.map(ips, &Direct.iaaddr(&1, 0, 0)))

  defp options(message, code) do
    for %Option{option_code: ^code, option_data: data} <- message.options, do: data
  end

  defp status(reply, iaid) do
    [code] =
      for <<^iaid::32, _::64, 13::16, _::16, code::16, _::binary>> <- options(reply, 3), do: code

    code
  end

  defp binding(iaid, ip, preferred, valid) do
    <<iaid::32, div(preferred, 2)::32, div(preferred * 4, 5)::32, 5::16, 24::16,
      IpUtil.ip6_to_binary(ip)::binary, preferred::32, valid::32>>
  end
end
