defmodule YellowDog.Worker.FlowAudit.NetFlowV9Test do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.FlowAudit.NetFlowV9, as: V9

  @gateway {192, 0, 2, 1}
  @now 1_800_000_000_000
  @wrap 4_294_967_296
  @v4 [{8, 4}, {12, 4}, {1, 4}, {2, 4}, {4, 1}, {22, 4}, {21, 4}]

  defp packet(sets, count, opts \\ []) do
    source = Keyword.get(opts, :source, 0)
    seq = Keyword.get(opts, :seq, 1)
    uptime = Keyword.get(opts, :uptime, 10_000)
    unix = div(@now, 1_000) + Keyword.get(opts, :seconds, 0)
    <<9::16, count::16, uptime::32, unix::32, seq::32, source::32, sets::binary>>
  end

  defp set(id, body) do
    padding = Integer.mod(-byte_size(body), 4)
    <<id::16, byte_size(body) + padding + 4::16, body::binary, 0::size(padding)-unit(8)>>
  end

  defp template(id, fields) do
    spec = for {field, len} <- fields, into: <<>>, do: <<field::16, len::16>>
    <<id::16, length(fields)::16, spec::binary>>
  end

  defp row(bytes \\ 100, first \\ 4_500, last \\ 9_500) do
    <<192, 0, 2, 2, 203, 0, 113, 7, bytes::32, 8::32, 6, first::32, last::32>>
  end

  defp seeded(opts \\ []) do
    raw = packet(set(0, template(256, @v4)), 1, opts)
    {cache, [], _} = V9.decode(V9.new(), @gateway, raw, @now)
    cache
  end

  test "decodes OPNsense dual-stack templates in wire order, ignoring OUT_* counters" do
    # ng_netflow emits both address families in one template FlowSet.
    common = [
      {10, 2},
      {14, 2},
      {2, 4},
      {1, 4},
      {24, 4},
      {23, 4},
      {22, 4},
      {21, 4},
      {7, 2},
      {11, 2},
      {6, 1},
      {4, 1},
      {5, 1},
      {16, 4},
      {17, 4},
      {13, 1},
      {9, 1}
    ]

    ipv4 = template(256, [{8, 4}, {12, 4}, {15, 4} | common])
    ipv6 = template(257, [{27, 16}, {28, 16}, {62, 16} | common])

    fields =
      <<12::16, 42::16, 3::32, 350::32, 12::32, 6000::32, 1000::32, 9200::32, 32_000::16, 443::16,
        0x12, 6, 0, 0::64, 24, 24>>

    first = <<192, 0, 2, 10, 198, 51, 100, 1, 0::32, fields::binary>>
    second = <<0x20010DB8::32, 1::96, 0x20010DB8::32, 9::96, 0::128, fields::binary>>
    raw = packet(set(0, ipv4 <> ipv6) <> set(256, first) <> set(257, second), 4)

    assert {_, [v4, v6], counters} = V9.decode(V9.new(), @gateway, raw, @now)
    assert counters == %{}

    assert v4 == %{
             src_ip: {192, 0, 2, 10},
             dst_ip: {198, 51, 100, 1},
             input_if: 12,
             output_if: 42,
             src_port: 32_000,
             dst_port: 443,
             protocol: 6,
             tcp_flags: 0x12,
             started_at_ms: @now - 9_000,
             ended_at_ms: @now - 800,
             exported_at_ms: @now,
             bytes: 350,
             packets: 3
           }

    assert v6 == %{
             v4
             | src_ip: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
               dst_ip: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 9}
           }
  end

  test "reuses templates across datagrams but isolates Source ID and exporter address" do
    cache = seeded()
    data = set(256, row() <> row(800))
    raw = packet(data, 2, seq: 2)
    assert {_, [], %{missing_template: 1}} = V9.decode(cache, {192, 0, 2, 10}, raw, @now)

    assert {_, [], %{missing_template: 1}} =
             V9.decode(cache, @gateway, packet(data, 2, source: 1), @now)

    assert {_, [%{bytes: 100, tcp_flags: 0}, %{bytes: 800}], stats} =
             V9.decode(cache, @gateway, raw, @now)

    assert stats == %{}
  end

  test "a missing template discards one set and never queues records for replay" do
    raw = packet(set(256, row()) <> set(0, template(256, @v4)) <> set(256, row(4)), 3)

    assert {cache, [%{bytes: 4}], %{missing_template: 1}} =
             V9.decode(V9.new(), @gateway, raw, @now)

    assert {_, [%{bytes: 45}], _} =
             V9.decode(cache, @gateway, packet(set(256, row(45)), 1, seq: 2), @now)
  end

  test "pre-template traffic cannot occupy the domain table or block a delayed first template" do
    data = packet(set(256, row()), 1, seq: 2, seconds: 1)
    empty = V9.new()
    assert {^empty, [], %{missing_template: 1}} = V9.decode(empty, @gateway, data, @now + 1000)
    template = packet(set(0, template(256, @v4)), 1)
    {cache, [], _} = V9.decode(empty, @gateway, template, @now + 1005)
    next = packet(set(256, row(55)), 1, seq: 3, seconds: 2)
    assert {_, [%{bytes: 55}], _} = V9.decode(cache, @gateway, next, @now + 2010)
  end

  test "a skipped set cannot hide more known records than the v9 header declares" do
    cache = seeded()
    raw = packet(set(257, row()) <> set(256, row() <> row()), 2, seq: 2)
    assert {^cache, [], %{invalid_packet: 1}} = V9.decode(cache, @gateway, raw, @now)
  end

  test "replacement respects arbitrary order, unknown elements and 64-bit counters" do
    fields = [{99, 3}, {2, 8}, {1, 8}, {4, 1}, {21, 4}, {22, 4}, {12, 4}, {8, 4}]
    defs = set(0, template(256, fields))

    data =
      <<42::24, @wrap + 3::64, @wrap + 9::64, 17, 7::32, 6::32, 192, 0, 2, 2, 203, 0, 113, 7>>

    raw = packet(defs <> set(256, data), 2, seq: 2)
    assert {_, [flow], _} = V9.decode(seeded(), @gateway, raw, @now)
    assert flow.bytes == @wrap + 9
    assert flow.packets == @wrap + 3
    assert flow.src_ip == {203, 0, 113, 7}
    assert flow.dst_ip == {192, 0, 2, 2}
    assert flow.protocol == 17
  end

  test "unsupported or options templates retire an earlier flow template with the same ID" do
    for fields <- [[{8, 4}], @v4 ++ [{8, 4}], [{27, 16} | tl(@v4)], [{8, 8} | tl(@v4)]] do
      raw = packet(set(0, template(256, fields)) <> set(256, row()), 2, seq: 2)

      assert {_, [], %{unsupported_template: 1, missing_template: 1}} =
               V9.decode(seeded(), @gateway, raw, @now)
    end

    opts = set(1, <<256::16, 4::16, 4::16, 1::16, 4::16, 34::16, 4::16>>)
    raw = packet(opts <> set(256, row()), 2, seq: 2)

    assert {_, [], %{skipped_set: 1, missing_template: 1}} =
             V9.decode(seeded(), @gateway, raw, @now)
  end

  test "32-bit sequence and uptime wrap independently without triggering a restart" do
    cache = seeded(seq: @wrap - 1, uptime: @wrap - 500)
    raw = packet(set(256, row(1, @wrap - 1000, 200)), 1, seq: 0, uptime: 500, seconds: 1)
    assert {_, [flow], stats} = V9.decode(cache, @gateway, raw, @now + 1000)
    assert stats == %{}
    assert flow.started_at_ms == @now - 500
    assert flow.ended_at_ms == @now + 700
  end

  test "reboot flushes templates, older datagrams cannot replace them, sequence gaps are advisory" do
    cache = seeded()
    raw = packet(set(256, row()), 1, seq: 5)
    assert {_, [_], %{sequence_gap: 1}} = V9.decode(cache, @gateway, raw, @now)
    previous = packet(set(0, template(256, [{1, 4}])), 1, seq: 0, seconds: -1)
    assert {^cache, [], %{stale_packet: 1}} = V9.decode(cache, @gateway, previous, @now)
    restart = packet(set(256, row()), 1, seq: 0, uptime: 100, seconds: 1)

    assert {_, [], %{restarts: 1, missing_template: 1}} =
             V9.decode(cache, @gateway, restart, @now + 1000)
  end

  test "same-second reordering preserves templates and does not simulate a reboot" do
    cache = seeded()
    delayed = packet(set(0, template(256, [{1, 4}])), 1, seq: 0, uptime: 9_980)
    assert {^cache, [], %{stale_packet: 1}} = V9.decode(cache, @gateway, delayed, @now)
    assert {_, [_], %{}} = V9.decode(cache, @gateway, packet(set(256, row()), 1, seq: 2), @now)
  end

  test "a future template cannot poison a domain after the exporter clock recovers" do
    cache = seeded()
    future = packet(set(0, template(256, [{1, 4}])), 1, seq: 2, seconds: 3600)
    assert {^cache, [], %{future_packet: 1}} = V9.decode(cache, @gateway, future, @now)

    data = packet(set(256, row()), 1, seq: 3)
    assert {_, [_], %{sequence_gap: 1}} = V9.decode(cache, @gateway, data, @now)
  end

  test "templates expire by collector time, refresh extends only the advertised template" do
    defs = set(0, template(256, @v4) <> template(257, @v4))
    {cache, [], _} = V9.decode(V9.new(), @gateway, packet(defs, 2), @now)
    refresh = packet(set(0, template(256, @v4)), 1, seq: 2)
    {cache, [], _} = V9.decode(cache, @gateway, refresh, @now + 1_000_000)
    data = packet(set(256, row(1)) <> set(257, row(2)), 2, seq: 3)

    assert {_, [%{bytes: 1}], %{expired_template: 1, missing_template: 1}} =
             V9.decode(cache, @gateway, data, @now + 1_800_000)

    assert {_, [], %{expired_template: 2, missing_template: 2}} =
             V9.decode(cache, @gateway, data, @now + 3_000_000)
  end

  test "retransmitted datagrams cannot inflate uploads but shared sequence numbers are valid" do
    raw = packet(set(256, row(10)), 1, seq: 2)
    another = packet(set(256, row(20)), 1, seq: 2)
    assert {state, [%{bytes: 10}], _} = V9.decode(seeded(), @gateway, raw, @now)
    assert {next, [%{bytes: 20}], _} = V9.decode(state, @gateway, another, @now)
    assert {^next, [], %{duplicate_packet: 1}} = V9.decode(next, @gateway, raw, @now + 10)
  end

  test "state is bounded per domain and per collector" do
    defs = for n <- 256..320, into: <<>>, do: template(n, @v4)
    raw = packet(set(0, defs) <> set(320, row()), 66)
    assert {_, [], %{capacity: 1, missing_template: 1}} = V9.decode(V9.new(), @gateway, raw, @now)

    cache =
      Enum.reduce(1..32, V9.new(), fn source, cache ->
        packet = packet(set(0, template(256, @v4)), 1, source: source)
        {next, [], _} = V9.decode(cache, @gateway, packet, @now)
        next
      end)

    raw = packet(set(0, template(256, @v4)), 1)
    assert {^cache, [], %{capacity: 1}} = V9.decode(cache, @gateway, raw, @now)
    assert {_, [], stats} = V9.decode(cache, @gateway, raw, @now + 1_800_000)
    assert stats == %{}
  end

  test "rejects malformed framing, short records, bad padding and impossible timestamps atomically" do
    cache = seeded()
    defs = set(0, template(257, @v4))
    valid = defs <> set(257, row())

    for frame <- [
          <<>>,
          <<10::16, 0::160>>,
          packet(valid, 0),
          packet(valid, 3),
          packet(<<256::16, 3::16, 0>>, 1),
          packet(<<256::16, 0xFFFF::16, 1>>, 1),
          packet(set(0, template(1, @v4)), 1),
          packet(set(0, template(256, [{8, 0}])), 1),
          packet(set(256, <<1, 2, 3, 4>>), 1),
          packet(set(256, row() <> <<1>>), 1),
          packet(set(256, row(1, 8, 4)), 1),
          packet(set(256, row(1, 10, 11_000)), 1),
          packet(valid <> <<1, 2, 3>>, 2)
        ] do
      assert {^cache, [], %{invalid_packet: 1}} = V9.decode(cache, @gateway, frame, @now)
    end
  end

  test "every truncated prefix of a template and flow datagram is rejected" do
    raw = packet(set(0, template(256, @v4)) <> set(256, row()), 2)

    for n <- 0..(byte_size(raw) - 1) do
      assert {_, [], %{invalid_packet: 1}} =
               V9.decode(V9.new(), @gateway, binary_part(raw, 0, n), @now)
    end
  end
end
