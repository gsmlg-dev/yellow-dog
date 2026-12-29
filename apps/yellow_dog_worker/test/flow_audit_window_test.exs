defmodule YellowDog.Worker.FlowAudit.WindowTest do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.FlowAudit.Window

  @now 1_800_000_000_000
  @client {192, 0, 2, 7}
  @other {192, 0, 2, 8}
  @peer {203, 0, 113, 42}
  @v6 {0x2001, 0xDB8, 1, 0, 0, 0, 0, 7}
  @peer6 {0x2001, 0xDB8, 2, 0, 0, 0, 0, 42}

  defp window(since \\ @now - 10_000) do
    config = %{
      "networks" => ["192.0.2.0/24", "2001:db8:1::/64"],
      "devices" => %{"192.0.2.7" => "phone", "2001:db8:1::7" => "phone"}
    }

    Window.new(config, since)
  end

  defp flow(src, dst, first, last, bytes \\ 100) do
    %{
      src_ip: src,
      dst_ip: dst,
      started_at_ms: first,
      ended_at_ms: last,
      exported_at_ms: last,
      bytes: bytes
    }
  end

  test "a probe requires one TCP pair and a fresh same-lease DNS answer outside the top 32" do
    probe = %{
      client: @other,
      peer: @peer,
      port: 443,
      domain: "probe.test",
      since_ms: @now - 5_000
    }

    up =
      Map.merge(
        flow(@other, @peer, @now - 2_000, @now - 1_500),
        %{src_port: 41000, dst_port: 443, protocol: 6, tcp_flags: 2}
      )

    down =
      Map.merge(
        flow(@peer, @other, @now - 2_000, @now - 1_500),
        %{dst_port: 41000, src_port: 443, protocol: 6, tcp_flags: 18}
      )

    lease = %{
      "ip" => "192.0.2.8",
      "mac" => "02:00:00:00:00:88",
      "starts_at_ms" => @now - 3_500,
      "expires_at_ms" => @now + 30_000
    }

    {:ok, w} = Window.replace_leases(window(), [lease], @now - 3_500)

    w =
      w
      |> Window.observe(@other, "probe.test.", [{@peer, 60}], @now - 4_000)
      |> Window.ingest(
        [up, %{down | dst_port: 41001}, %{down | tcp_flags: 16}, %{down | tcp_flags: 2}],
        @now
      )

    assert :unpaired = Window.probe(w, probe, @now)
    w = Window.ingest(w, [down], @now)
    assert :no_matching_dns = Window.probe(w, probe, @now)
    w = Window.observe(w, @other, "probe.test.", [{@peer, 1}], @now - 3_000)
    assert :no_matching_dns = Window.probe(w, probe, @now)
    w = Window.observe(w, @other, "probe.test.", [{@peer, 60}], @now - 2_100)
    others = for i <- 1..40, do: flow(@client, {198, 51, 100, i}, @now - 1_000, @now)
    w = Window.ingest(w, others, @now)
    refute Enum.any?(Window.snapshot(w, @now).rows, &(&1["peer"] == "203.0.113.42"))
    assert :matched_lease = Window.probe(w, probe, @now)
    assert :no_flow = Window.probe(w, %{probe | since_ms: @now - 1_000}, @now)
    assert :wrong_network = Window.probe(w, %{probe | peer: @client}, @now)
    later = Map.merge(down, flow(@peer, @other, @now + 6_000, @now + 6_000))
    reused = window() |> Window.ingest([up, later], @now + 6_000)
    assert :unpaired = Window.probe(reused, probe, @now + 6_000)
  end

  test "groups bidirectional traffic by device and peer without sharing other clients' answers" do
    rows = [
      flow(@client, @peer, @now - 1_000, @now),
      flow(@peer, @client, @now - 1_000, @now, 900),
      flow(@other, @peer, @now - 1_000, @now - 500),
      flow(@peer6, @v6, @now, @now, 200)
    ]

    state =
      window()
      |> Window.observe(@client, "Peer.Example.", [{@peer, 10}], @now - 3_000)
      |> Window.ingest(rows, @now)
      |> Window.observe(@v6, "ipv6.example", [{@peer6, 10}], @now - 1_000)

    assert %{rows: [phone, ipv6, other], dropped: 0, excluded: 0} = Window.snapshot(state, @now)

    assert phone == %{
             "device" => "phone",
             "identity" => "static",
             "peer" => "203.0.113.42",
             "domains" => ["peer.example"],
             "upload_bytes" => 100,
             "download_bytes" => 900,
             "flows" => 2,
             "last_seen_ms" => @now
           }

    assert ipv6["device"] == "phone"
    assert ipv6["peer"] == "2001:db8:2::2a"
    assert ipv6["download_bytes"] == 200
    assert ipv6["domains"] == ["ipv6.example"]
    assert other["device"] == "192.0.2.8"
    assert other["domains"] == []
  end

  test "cross-family DNS evidence requires the same explicit device binding" do
    unbound = put_elem(@v6, 7, 8)

    state =
      window()
      |> Window.observe(@client, "dual.example", [{@peer6, 10}], @now - 1_000)
      |> Window.observe(@other, "other.example", [{@peer6, 10}], @now - 1_000)
      |> Window.ingest([flow(@v6, @peer6, @now, @now), flow(unbound, @peer6, @now, @now)], @now)

    assert Map.new(Window.snapshot(state, @now).rows, &{&1["device"], &1["domains"]}) ==
             %{"phone" => ["dual.example"], "2001:db8:1::8" => []}
  end

  test "late export respects the original TTL, including the 999ms v9 rounding tolerance" do
    start = @now - 1_800_000

    state =
      window(start - 20_000)
      |> Window.observe(@client, "expired", [{@peer, 1}], start - 1_000)
      |> Window.observe(@client, "before", [{@peer, 5}], start - 2_000)
      |> Window.observe(@client, "rounded", [{@peer, 1}], start + 999)
      |> Window.observe(@client, "after", [{@peer, 5}], start + 1_000)
      |> Window.observe(@client, "empty", [{@peer, 0}], start)
      |> Window.observe(@client, "bad..name", [{@peer, 5}], start)
      |> Window.observe(@client, "x\nexample", [{@peer, 5}], start)
      |> Window.prune(@now)
      |> Window.ingest([flow(@client, @peer, start, @now)], @now)

    assert %{rows: [%{"domains" => ["rounded", "before"]}]} = Window.snapshot(state, @now)
    assert %{rows: []} = Window.snapshot(state, @now + 300_001)
    Window.prune(state, @now + 307_000)
    assert :ets.info(state.dns, :size) == 0
    assert :ets.info(state.flows, :size) == 0
  end

  test "a flow that started before configuration cannot inherit the new label or DNS history" do
    records = [
      flow(@client, @peer, @now - 1_000, @now - 100),
      flow(@client, @peer, @now - 999, @now)
    ]

    state =
      window(@now)
      |> Window.observe(@client, "old", [{@peer, 60}], @now - 1_000)
      |> Window.observe(@client, "current", [{@peer, 60}], @now)
      |> Window.ingest(records, @now)

    assert %{
             rows: [
               %{"device" => "phone", "domains" => ["current"]},
               %{"device" => "192.0.2.7", "domains" => []}
             ]
           } = Window.snapshot(state, @now)
  end

  test "rejects bad clocks, invalid counters and non-external flows" do
    records = [
      flow(@client, @peer, @now, @now - 1),
      flow(@client, @peer, @now, @now + 1_000),
      flow(@client, @peer, @now, @now, -1),
      %{flow(@client, @peer, @now, @now) | exported_at_ms: @now - 1},
      flow(@client, @peer, @now - 400_000, @now - 300_001),
      flow(@client, @other, @now, @now),
      flow(@peer, @peer, @now, @now),
      flow(@client, {239, 0, 0, 1}, @now, @now),
      flow(@client, {255, 255, 255, 255}, @now, @now),
      flow(@client, @peer6, @now, @now)
    ]

    state = Window.ingest(window(), records, @now)
    assert %{rows: [], dropped: 4, excluded: 6} = Window.snapshot(state, @now)
  end

  test "retains bounded, distinct candidate names and saturates wire counters" do
    state =
      Enum.reduce(1..10, window(), fn i, state ->
        Window.observe(state, @client, "p#{i}.example", [{@peer, 10}], @now - 10 + i)
      end)
      |> Window.observe(@client, "p10.example", [{@peer, 20}], @now)

    max = 18_446_744_073_709_551_615
    records = [flow(@client, @peer, @now, @now, max), flow(@client, @peer, @now, @now)]

    assert %{rows: [row], dropped: 3} =
             state |> Window.ingest(records, @now) |> Window.snapshot(@now)

    assert row["domains"] == ["p10.example", "p9.example", "p8.example"]
    assert row["upload_bytes"] == max
    assert row["flows"] == 2
  end

  defp connection(t, port) do
    flow(@other, @peer, t, t + 100)
    |> Map.merge(%{protocol: 6, src_port: port, dst_port: 443, tcp_flags: 2})
  end

  test "a late lease feed reattributes by event time without leaking DNS across a handover" do
    w = window(@now - 300_000)

    old = %{
      "ip" => "192.0.2.8",
      "mac" => "02:00:00:00:00:01",
      "starts_at_ms" => @now - 90_000,
      "expires_at_ms" => @now + 30_000
    }

    next = %{old | "mac" => "02:00:00:00:00:02", "starts_at_ms" => @now - 25_000}
    w = Window.observe(w, @other, "old.example", [{@peer, 600}], @now - 70_000)
    {:ok, w} = Window.replace_leases(w, [old], @now - 55_000)
    w = Window.ingest(w, [connection(@now - 24_999, 1250), connection(@now - 25_001, 1251)], @now)
    {:ok, w} = Window.replace_leases(w, [next], @now)
    assert %{rows: [fresh, prior]} = Window.snapshot(w, @now)
    assert prior["identity"] == "lease" and fresh["identity"] == "lease"
    refute prior["device"] == fresh["device"]
    assert prior["domains"] == ["old.example"]
    assert fresh["domains"] == []
    w = Window.observe(w, @other, "new.example", [{@peer, 120}], @now - 25_000)

    assert %{rows: [%{"domains" => ["new.example"]}, %{"domains" => ["old.example"]}]} =
             Window.snapshot(w, @now)
  end

  test "lease aliases cross address families and static labels take precedence" do
    client6 = put_elem(@v6, 7, 8)

    v4 = %{
      "ip" => "192.0.2.8",
      "mac" => "02:00:00:00:00:03",
      "starts_at_ms" => @now - 60_000,
      "expires_at_ms" => @now + 60_000
    }

    v6 = %{v4 | "ip" => "2001:db8:1::8"}
    {:ok, w} = Window.replace_leases(window(), [v4, v6, %{v4 | "ip" => "192.0.2.7"}], @now)

    w =
      w
      |> Window.observe(@other, "dual.example", [{@peer6, 60}], @now - 2_000)
      |> Window.ingest(
        [flow(client6, @peer6, @now, @now), flow(@client, @peer, @now - 100, @now - 100)],
        @now
      )

    assert %{
             rows: [
               %{"identity" => "lease", "domains" => ["dual.example"]},
               %{"identity" => "static", "device" => "phone"}
             ]
           } = Window.snapshot(w, @now)
  end

  test "warmup, absent evidence, collector losses and DNS restarts suppress bypass" do
    w =
      window(@now - 180_000)
      |> Window.ingest(
        [
          connection(@now - 50_000, 1201),
          connection(@now - 30_000, 1202),
          connection(@now - 10_000, 1203)
        ],
        @now
      )

    provider = {:running, @now - 180_000}
    assert %{dns_status: :disabled, alerts: []} = Window.snapshot(w, @now)
    assert %{dns_status: :degraded, alerts: []} = Window.snapshot(w, @now, provider)
    w = Window.observe(w, @other, "unrelated.example", [{{203, 0, 113, 11}, 90}], @now - 70_000)

    assert %{
             dns_status: :ready,
             alerts: [%{"kind" => "dns_bypass", "evidence" => %{"connections" => 3}}]
           } =
             Window.snapshot(w, @now, provider)

    # A snapshot can be ready while all starts still belong to the warm-up period.
    assert %{dns_status: :ready, alerts: []} = Window.snapshot(w, @now, {:running, @now - 70_000})

    assert %{dns_status: :warming, alerts: []} =
             Window.snapshot(w, @now, {:running, @now - 58_000})

    assert %{dns_status: :degraded, alerts: []} =
             Window.snapshot(Window.loss(w, @now - 20_000), @now, provider)

    w = Window.observe(w, @other, "matched.example", [{@peer, 90}], @now - 70_000)
    assert %{dns_status: :ready, alerts: []} = Window.snapshot(w, @now, provider)
  end

  test "an address change splits an apparent heartbeat into separate devices" do
    records = for i <- 0..5, do: connection(@now - 90_000 + i * 15_000, 2100 + i)
    w = window(@now - 120_000) |> Window.ingest(records, @now)
    assert %{alerts: [%{"kind" => "beaconing"}]} = Window.snapshot(w, @now)

    old = %{
      "ip" => "192.0.2.8",
      "mac" => "02:00:00:00:00:01",
      "starts_at_ms" => @now - 110_000,
      "expires_at_ms" => @now + 1_000
    }

    next = %{old | "mac" => "02:00:00:00:00:02", "starts_at_ms" => @now - 50_000}
    {:ok, w} = Window.replace_leases(w, [old], @now - 60_000)
    {:ok, w} = Window.replace_leases(w, [next], @now)
    assert %{alerts: [], rows: [_, _]} = Window.snapshot(w, @now)
  end

  test "alert aggregation includes destinations beyond the 32-row presentation limit" do
    w =
      Window.new(
        %{"networks" => ["192.0.2.0/24"], "quiet_end_utc" => 0, "upload_threshold_bytes" => 3300},
        @now - 50_000
      )

    many = for i <- 1..33, do: flow(@client, {203, 0, 113, i}, @now - 1000, @now)

    assert %{
             alerts: [%{"kind" => "asymmetric_upload", "evidence" => %{"upload_bytes" => 3300}}],
             rows: rows
           } =
             w |> Window.ingest(many, @now) |> Window.snapshot(@now)

    assert length(rows) == 32
  end

  test "full flow windows retain ties, aggregate existing keys and admit newer flow ends" do
    t = @now - 1_000
    records = for port <- 1..16_384, do: connection(t, port)
    w = Window.ingest(window(), records, @now)
    oldest = :ets.first(w.flows)
    assert w.dropped == 0

    w = Window.ingest(w, [connection(t - 1, 20_000), connection(t, 20_001), hd(records)], @now)
    assert w.dropped == 2
    assert :ets.first(w.flows) == oldest
    assert [{^oldest, 200, 2}] = :ets.lookup(w.flows, oldest)
    assert elem(:ets.last(w.flows), 4) == 16_384

    w = Window.ingest(w, [flow(@v6, @peer6, @now, @now)], @now)
    assert w.dropped == 3
    assert w.loss_at == @now
    assert :ets.info(w.flows, :size) == 16_384
    refute :ets.member(w.flows, oldest)
    assert {@now, @now, @v6, @peer6, _, _, _, _, true} = :ets.last(w.flows)
  end

  test "full DNS windows keep ties and refreshed keys without growing the age index" do
    t = @now - 1_000
    answers = for i <- 0..8_191, do: {{203, 0, div(i, 256), rem(i, 256)}, 60}
    w = Window.observe(window(), @client, "original.test", answers, t)
    assert {^t, first} = :ets.first(w.dns_age)
    {_, peer} = first

    w =
      w
      |> Window.observe(@v6, "late.test", [{@peer6, 60}], t - 1)
      |> Window.observe(@v6, "equal.test", [{@peer6, 60}], t)
      |> Window.observe(@client, "fresh.test", [{peer, 60}], @now)
      |> Window.observe(@client, "delayed.test", [{peer, 60}], t - 5)

    assert w.dropped == 2
    refute :ets.member(w.dns, {@v6, @peer6})
    assert {^t, stale} = :ets.first(w.dns_age)
    refute stale == first

    w = Window.observe(w, @v6, "new.test", [{@peer6, 60}], @now)
    assert w.dropped == 3
    assert w.loss_at == @now
    assert :ets.info(w.dns, :size) == 8_192
    assert :ets.info(w.dns_age, :size) == 8_192
    refute :ets.member(w.dns, stale)
    assert :ets.member(w.dns, {@v6, @peer6})
    assert :ets.member(w.dns_age, {@now, first})

    assert Enum.map(:ets.lookup_element(w.dns, first, 2), &elem(&1, 2)) ==
             ["fresh.test", "original.test", "delayed.test"]
  end

  test "pruning moves DNS age to the most recent surviving answer and clears empty keys" do
    key = {@client, @peer}

    w =
      window()
      |> Window.observe(@client, "long.test", [{@peer, 600}], @now - 100)
      |> Window.observe(@client, "short.test", [{@peer, 1}], @now)

    assert :ets.tab2list(w.dns_age) == [{{@now, key}}]
    w = Window.prune(w, @now + 2_102_000)
    assert :ets.tab2list(w.dns_age) == [{{@now - 100, key}}]
    assert [{_, _, "long.test"}] = :ets.lookup_element(w.dns, key, 2)
    w = Window.prune(w, @now + 2_701_000)
    assert :ets.info(w.dns_age, :size) == 0
    assert :ets.info(w.dns, :size) == 0
    assert w.dropped == 0
  end

  test "limits both histories, truncates to the most recent 32 peers and frees capacity" do
    records =
      for i <- 0..16_384,
          do: flow(@client, {203, 0, div(i, 256), rem(i, 256)}, @now - i, @now - i)

    answers = for i <- 0..8_192, do: {{203, 0, div(i, 256), rem(i, 256)}, 1}

    state =
      window()
      |> Window.observe(@client, "host.example", answers, @now)
      |> Window.ingest(records, @now)

    assert %{dropped: 2, rows: rows} = Window.snapshot(state, @now)
    assert length(rows) == 32
    assert hd(rows)["peer"] == "203.0.0.0"
    assert List.last(rows)["peer"] == "203.0.0.31"
    assert :ets.info(state.flows, :size) == 16_384
    assert :ets.info(state.dns, :size) == 8_192

    Window.prune(state, @now + 2_200_000)
    assert :ets.info(state.flows, :size) == 0
    assert :ets.info(state.dns, :size) == 0
    assert :ets.info(state.dns_age, :size) == 0
  end
end
