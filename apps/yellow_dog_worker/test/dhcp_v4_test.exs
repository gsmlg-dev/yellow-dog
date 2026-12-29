defmodule YellowDog.Worker.Dhcp.V4Test do
  use ExUnit.Case, async: true

  alias DHCPv4.Message
  alias YellowDog.Worker.Dhcp.{Pool, V4}

  @config %{
    "server_id" => "10.0.0.2",
    "subnet" => "10.0.0.0/24",
    "range_start" => "10.0.0.20",
    "range_end" => "10.0.0.21",
    "router" => "10.0.0.1",
    "dns_servers" => ["10.0.0.2", "10.0.0.3"],
    "lease_time" => 3600,
    "reservations" => [],
    "excluded" => []
  }
  @zero {0, 0, 0, 0}
  @broadcast {255, 255, 255, 255}
  @ip {10, 0, 0, 20}
  @mac <<2, 3, 4, 5, 6, 7>>
  @id <<255, 0, 0, 0, 1, 0, 2, 3, 4, 5>>
  @hint <<50, 4, 10, 0, 0, 20>>
  @server <<54, 4, 10, 0, 0, 2>>
  @select @hint <> @server

  # Assemble client datagrams independently of the ex_dhcp encoder.
  defp packet(type, options, fields \\ []) do
    xid = fields[:xid] || 123
    mac = fields[:mac] || @mac
    {a, b, c, d} = fields[:ciaddr] || @zero

    id =
      case Keyword.get(fields, :id, @id) do
        nil -> <<>>
        value -> <<61, byte_size(value), value::binary>>
      end

    <<1, 1, 6, 0, xid::32, 0::16, fields[:flags] || 0::16, a, b, c, d, 0::64,
      fields[:giaddr] || 0::32, mac::binary-size(6), 0::80, 0::512, 0::1024, 99, 130, 83, 99, 0,
      53, 1, type, 0, options::binary, id::binary, 255, 0>>
  end

  defp run_packet(packet, state, now, peer \\ @zero, config \\ @config),
    do: V4.handle(packet, peer, config, state, now)

  defp decode(bytes) do
    assert byte_size(bytes) in 300..548
    assert {:ok, message} = Message.decode(bytes)
    assert message.op == 2
    assert [%{type: 53} | _] = message.options
    options = Map.new(message.options, &{&1.type, &1.value})
    assert options[54] == <<10, 0, 0, 2>>
    {message, options}
  end

  defp offered do
    {:ok, state, {@broadcast, _}} = run_packet(packet(1, @hint), Pool.new(nil), 100)
    state
  end

  defp bound do
    {:ok, state, {@broadcast, _}} = run_packet(packet(3, @select), offered(), 101)
    state
  end

  test "DORA separates pending and active state, echoes ID and separates server from router" do
    discover = packet(1, @hint, flags: 0x8000)
    assert {:ok, pending, {@broadcast, offer}} = run_packet(discover, Pool.new(nil), 100)
    assert pending.leases == %{}
    assert Map.has_key?(pending.offers, @ip)
    {message, opts} = decode(offer)
    assert %{yiaddr: @ip, xid: 123, ciaddr: @zero, flags: 0x8000} = message
    assert opts[53] == <<2>>
    assert opts[61] == @id
    assert opts[3] == <<10, 0, 0, 1>>
    assert opts[6] == <<10, 0, 0, 2, 10, 0, 0, 3>>
    assert opts[1] == <<255, 255, 255, 0>>
    assert opts[51] == <<3600::32>>

    request = packet(3, @select)
    assert {:ok, active, {@broadcast, ack}} = run_packet(request, pending, 101)
    assert active.offers == %{}
    assert %{key: {@id, @mac}, until: 3701} = active.leases[@ip]
    {message, opts} = decode(ack)
    assert %{yiaddr: @ip, xid: 123, ciaddr: @zero} = message
    assert opts[53] == <<5>>
    assert opts[61] == @id
    assert opts[51] == <<3600::32>>

    assert {:ok, ^active, {@broadcast, retry}} = run_packet(request, active, 104)
    {_, opts} = decode(retry)
    assert opts[51] == <<3597::32>>
  end

  test "foreign selection is silent and cancels only the corresponding offer" do
    state = offered()
    other_server = @hint <> <<54, 4, 10, 0, 0, 1>>
    assert {:ok, ^state, :none} = run_packet(packet(3, other_server, xid: 124), state, 101)
    assert {:ok, cancelled, :none} = run_packet(packet(3, other_server), state, 101)
    assert cancelled.offers == %{}
    assert cancelled.leases == %{}
  end

  test "a mismatched transaction cannot commit an offer and NAK contains no lease" do
    state = offered()
    assert {:ok, ^state, {@broadcast, nak}} = run_packet(packet(3, @select, xid: 124), state, 101)
    {message, opts} = decode(nak)
    assert %{yiaddr: @zero, ciaddr: @zero, xid: 124} = message
    assert opts == %{53 => <<6>>, 54 => <<10, 0, 0, 2>>, 61 => @id}
  end

  test "INIT-REBOOT stays silent for an unknown on-link binding and rejects a wrong link" do
    state = Pool.new(nil)
    assert :drop = run_packet(packet(3, @hint), state, 100)
    foreign = packet(3, <<50, 4, 10, 0, 1, 20>>)
    assert {:ok, ^state, {@broadcast, nak}} = run_packet(foreign, state, 100)
    {_, opts} = decode(nak)
    assert opts[53] == <<6>>
  end

  test "INIT-REBOOT, renewal and rebinding use the current binding and refresh the lease" do
    reboot = packet(3, @hint, xid: 124)
    assert {:ok, state, {@broadcast, ack}} = run_packet(reboot, bound(), 200)
    {_, opts} = decode(ack)
    assert opts[53] == <<5>>

    for flags <- [0, 0x8000] do
      renew = packet(3, <<>>, ciaddr: @ip, xid: 125, flags: flags)
      assert {:ok, renewed, {@ip, bytes}} = run_packet(renew, state, 300, @ip)
      assert renewed.leases[@ip].until == 3900
      {message, opts} = decode(bytes)
      assert %{ciaddr: @ip, yiaddr: @ip, xid: 125} = message
      assert opts[53] == <<5>>
      assert opts[51] == <<3600::32>>
      assert :drop = run_packet(renew, state, 300, {10, 0, 0, 21})
    end
  end

  test "release and decline require ownership and only decline quarantines an address" do
    state = bound()
    release = packet(7, @server, ciaddr: @ip)

    assert {:ok, ^state, :none} =
             run_packet(packet(7, @server, ciaddr: @ip, id: nil), state, 200, @ip)

    assert {:ok, released, :none} = run_packet(release, state, 200, @ip)
    assert released.leases == %{}
    assert released.declined == %{}
    assert {:ok, ^state, :none} = run_packet(packet(4, @select, id: <<0, 1>>), state, 200)
    assert {:ok, declined, :none} = run_packet(packet(4, @select), state, 200)
    assert declined.leases == %{}
    assert Map.has_key?(declined.declined, @ip)
    assert {:ok, _, {_, offer}} = run_packet(packet(1, @hint), declined, 201)
    {message, _} = decode(offer)
    assert message.yiaddr == {10, 0, 0, 21}
  end

  test "INFORM supplies configuration without an allocation or lease timers" do
    state = Pool.new(nil)
    request = packet(8, <<>>, ciaddr: @ip)
    config = Map.delete(@config, "router")
    assert {:ok, ^state, {@ip, ack}} = run_packet(request, state, 100, @ip, config)
    {message, opts} = decode(ack)
    assert message.yiaddr == @zero
    assert opts[53] == <<5>>
    assert opts[6] != nil
    refute Enum.any?([3, 51, 58, 59], &Map.has_key?(opts, &1))
  end

  test "hardware fallback and opaque client IDs do not alias" do
    state = bound()
    assert {:ok, _, {_, offer}} = run_packet(packet(1, @hint, id: nil), state, 120)
    {message, opts} = decode(offer)
    assert message.yiaddr == {10, 0, 0, 21}
    refute Map.has_key?(opts, 61)
    assert {:ok, _, {_, offer}} = run_packet(packet(1, @hint, id: <<0, 1>>), state, 120)
    {message, _} = decode(offer)
    assert message.yiaddr == {10, 0, 0, 21}
  end

  test "one client ID keeps one dynamic address even if the MAC changes" do
    state = bound()
    discover = packet(1, <<>>, mac: <<2, 8, 7, 6, 5, 4>>)
    assert {:ok, next, {_, bytes}} = run_packet(discover, state, 200)
    {message, _} = decode(bytes)
    assert message.yiaddr == @ip
    assert Map.keys(next.offers) == [@ip]
  end

  test "an explicit hint cannot bypass a MAC reservation or exclusion" do
    config =
      Map.put(@config, "reservations", [%{"mac" => "02:03:04:05:06:07", "ip" => "10.0.0.20"}])

    stranger = packet(1, @hint, mac: <<2, 8, 7, 6, 5, 4>>, id: nil)
    assert {:ok, next, {_, bytes}} = run_packet(stranger, Pool.new(nil), 100, @zero, config)
    {message, _} = decode(bytes)
    assert message.yiaddr == {10, 0, 0, 21}
    assert {:ok, _, {_, bytes}} = run_packet(packet(1, <<>>), next, 100, @zero, config)
    {message, _} = decode(bytes)
    assert message.yiaddr == @ip
    excluded = Map.put(config, "excluded", ["10.0.0.21"])
    assert :drop = run_packet(stranger, Pool.new(nil), 100, @zero, excluded)
  end

  test "an expired or released client cannot reclaim another client's active address" do
    a = bound()
    assert {:ok, released, :none} = run_packet(packet(7, @server, ciaddr: @ip), a, 200, @ip)
    b = [id: <<1, 42>>, mac: <<2, 8, 7, 6, 5, 4>>]

    for {state, now} <- [{released, 201}, {a, 3701}] do
      assert {:ok, next, {_, _}} = run_packet(packet(1, @hint, b), state, now)
      assert {:ok, active, {_, _}} = run_packet(packet(3, @select, b), next, now)
      assert active.leases[@ip].key == {b[:id], b[:mac]}
      assert {:ok, pending, {_, bytes}} = run_packet(packet(1, @hint), active, now + 1)
      {message, _} = decode(bytes)
      assert message.yiaddr == {10, 0, 0, 21}
      assert pending.leases == active.leases
    end
  end

  test "off-link or multicast peers cannot trigger a broadcast response" do
    for peer <- [{10, 0, 1, 23}, {239, 1, 2, 3}, @broadcast] do
      assert :drop = run_packet(packet(1, @hint), Pool.new(nil), 100, peer)
    end
  end

  test "loopback simulation is limited to an explicitly loopback-bound listener" do
    peer = {127, 0, 0, 1}
    config = Map.merge(@config, %{"listen_address" => "127.0.0.1", "server_id" => "127.0.0.1"})
    discover = packet(1, @hint)
    assert :drop = run_packet(discover, Pool.new(nil), 100, peer)
    assert {:ok, state, {_, _}} = run_packet(discover, Pool.new(nil), 100, peer, config)
    request = packet(3, @hint <> <<54, 4, 127, 0, 0, 1>>)
    assert {:ok, active, {_, _}} = run_packet(request, state, 101, peer, config)
    assert Map.has_key?(active.leases, @ip)
  end

  test "maximal opaque ID fits minimum DHCP datagram size alongside four DNS servers" do
    config = Map.put(@config, "dns_servers", ["10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5"])
    id = :binary.copy(<<255>>, 255)

    assert {:ok, _, {_, offer}} =
             run_packet(packet(1, @hint, id: id), Pool.new(nil), 120, @zero, config)

    {_, opts} = decode(offer)
    assert opts[61] == id
    assert byte_size(opts[6]) == 16
  end

  test "malformed packets, unsupported relays, and invalid message states are silent" do
    for invalid <- [
          <<1, 2>>,
          packet(1, <<82, 2, 0, 0>>),
          packet(1, <<>>, giaddr: 1),
          packet(1, <<>>, mac: <<0::48>>),
          packet(1, <<>>, mac: <<1, 0, 0, 0, 0, 1>>),
          packet(1, <<50, 2, 1, 2>>),
          packet(1, @server),
          packet(1, <<61, 2, 0, 1>>),
          packet(2, <<>>),
          packet(3, @server),
          packet(3, <<>>),
          packet(4, @hint),
          packet(7, @server),
          packet(8, <<>>)
        ] do
      assert :drop = run_packet(invalid, Pool.new(nil), 100)
    end
  end
end
