defmodule YellowDog.Worker.FlowAudit.OPNsenseExportTest do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.FlowAudit.{NetFlowV9, Window}

  # Synthetic wire examples based on opnsense/src stable/26.7,
  # sys/netgraph/netflow/{netflow_v9.c,netflow_v9.h,netflow.h}.
  # The flow IDs are 0xff + the flow type (1 for v4, 4 for v6).
  @exporter {192, 0, 2, 1}
  @now 1_800_000_000_000
  @uptime 720_000
  @client4 <<192, 0, 2, 7>>
  @peer4 <<198, 51, 100, 91>>
  @client6 <<0x2001::16, 0xDB8::16, 1::16, 7::80>>
  @peer6 <<0x2001::16, 0xDB8::16, 2::16, 91::80>>
  @config %{"networks" => ["192.0.2.0/24", "2001:db8:1::/64"]}

  test "packed records, per-set padding and separate return flows preserve both LAN directions" do
    up = record(@client4, @peer4, 4, 501, @uptime)
    down = record(@peer4, @client4, 4, 3_876, @uptime, :reply)
    v6 = record(@client6, @peer6, 4, 701, @uptime)
    assert byte_size(up) == 57
    assert byte_size(v6) == 93

    # Two templates and three records. Only the end of each FlowSet is padded.
    sets =
      <<256::16, 120::16, up::binary, down::binary, 0::16, 259::16, 100::16, v6::binary, 0::24>>

    wire = packet(0, 9, 5, templates(4) <> sets)
    assert {_, [upload, reply, ipv6], stats} = decode(%{}, wire, @now)
    assert stats == %{}

    assert %{
             input_if: 13,
             output_if: 3,
             src_port: 39_002,
             dst_port: 443,
             protocol: 6,
             tcp_flags: 0x1B,
             packets: 5,
             bytes: 501
           } = upload

    assert upload.started_at_ms == @now - 20_000
    assert upload.ended_at_ms == @now - 16_000
    assert reply.src_ip == upload.dst_ip and reply.dst_ip == upload.src_ip
    assert %{input_if: 3, output_if: 13, src_port: 443, dst_port: 39_002} = reply

    # The answer was valid at connection start, though expired by export time.
    window =
      Window.new(@config, @now - 120_000)
      |> Window.observe(upload.src_ip, "lab.test.", [{upload.dst_ip, 3}], @now - 21_000)
      |> Window.ingest([upload, reply, ipv6], @now)

    assert %{
             dropped: 0,
             excluded: 0,
             rows: [
               %{
                 "device" => "192.0.2.7",
                 "peer" => "198.51.100.91",
                 "flows" => 2,
                 "upload_bytes" => 501,
                 "download_bytes" => 3_876,
                 "domains" => ["lab.test"]
               },
               %{
                 "device" => "2001:db8:1::7",
                 "peer" => "2001:db8:2::5b",
                 "flows" => 1,
                 "upload_bytes" => 701,
                 "download_bytes" => 0,
                 "domains" => []
               }
             ]
           } = Window.snapshot(window, @now)
  end

  test "a cold collector recovers on the next active export after ten minutes" do
    early = record(@client4, @peer4, 4, 1_234, @uptime - 600_000)
    first = packet(-600, 7, 1, <<256::16, 64::16, early::binary, 0::24>>)
    assert {empty, [], %{missing_template: 1}} = decode(%{}, first, @now - 600_000)
    assert empty == NetFlowV9.new()

    # ng_netflow attaches both templates to a data packet as traffic resumes.
    up = record(@client4, @peer4, 4, 501, @uptime)
    refresh = packet(0, 8, 3, templates(4) <> <<256::16, 64::16, up::binary, 0::24>>)
    assert {cache, [%{bytes: 501}], _} = decode(empty, refresh, @now)

    v6 = record(@peer6, @client6, 4, 815, @uptime + 1_000, :reply)
    next = packet(1, 9, 1, <<259::16, 100::16, v6::binary, 0::24>>)
    assert {^cache, [], %{future_packet: 1}} = decode(cache, next, @now)
    assert {_, [%{bytes: 815}], stats} = decode(cache, next, @now + 1_000)
    assert stats == %{}
  end

  test "late exports decode but flow ends outside the five-minute window stay excluded" do
    old = record(@client4, @peer4, 4, 501, @uptime - 285_000)
    current = record(@client4, @peer4, 4, 502, @uptime - 284_000)
    sets = <<256::16, 120::16, old::binary, current::binary, 0::16>>
    assert {_, [_, _] = records, _} = decode(%{}, packet(0, 1, 4, templates(4) <> sets), @now)

    snapshot =
      Window.new(@config, @now - 360_000)
      |> Window.ingest(records, @now)
      |> Window.snapshot(@now)

    assert %{excluded: 1, dropped: 0, rows: [%{"flows" => 1, "upload_bytes" => 502}]} = snapshot
  end

  test "eight-byte counter templates keep high bits and offsets for both families" do
    # Standard network-order compatibility case. The stock gateway uses four bytes.
    bytes = 0x1_0000_0010
    up = record(@client4, @peer4, 8, bytes, @uptime)
    down = record(@peer6, @client6, 8, bytes + 1, @uptime, :reply)
    sets = <<256::16, 80::16, up::binary, 0::24, 259::16, 116::16, down::binary, 0::24>>
    assert {_, [a, b], stats} = decode(%{}, packet(0, 10, 4, templates(8) <> sets), @now)
    assert stats == %{}
    assert %{bytes: ^bytes, dst_port: 443, packets: 5} = a
    assert b.bytes == bytes + 1 and b.dst_port == 39_002
    assert b.ended_at_ms == @now - 16_000
  end

  defp decode(cache, wire, now), do: NetFlowV9.decode(cache, @exporter, wire, now)

  defp packet(seconds, sequence, count, sets) do
    <<9::16, count::16, @uptime + seconds * 1_000::32, div(@now, 1_000) + seconds::32,
      sequence::32, 0::32, sets::binary>>
  end

  defp templates(width) do
    shared = [
      {10, 2},
      {14, 2},
      {2, width},
      {1, width},
      {24, width},
      {23, width},
      {22, 4},
      {21, 4},
      {7, 2},
      {11, 2},
      {6, 1},
      {4, 1},
      {5, 1},
      {16, 4},
      {17, 4},
      {9, 1},
      {13, 1}
    ]

    fields = for {id, size} <- shared, into: <<>>, do: <<id::16, size::16>>

    <<0::16, 172::16, 256::16, 20::16, 8::16, 4::16, 12::16, 4::16, 15::16, 4::16, fields::binary,
      259::16, 20::16, 27::16, 16::16, 28::16, 16::16, 62::16, 16::16, fields::binary>>
  end

  defp record(src, dst, width, bytes, uptime, direction \\ :request) do
    {input, output, sport, dport} =
      if direction == :request, do: {13, 3, 39_002, 443}, else: {3, 13, 443, 39_002}

    mask = if byte_size(src) == 4, do: 24, else: 64

    <<src::binary, dst::binary, 0::size(byte_size(src))-unit(8), input::16, output::16,
      5::size(width)-unit(8), bytes::size(width)-unit(8), 0::size(width)-unit(16),
      uptime - 20_000::32, uptime - 16_000::32, sport::16, dport::16, 0x1B, 6, 0, 0::64, mask,
      mask>>
  end
end
