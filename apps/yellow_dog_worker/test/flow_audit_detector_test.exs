defmodule YellowDog.Worker.FlowAudit.DetectorTest do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.FlowAudit.Detector

  @midnight DateTime.to_unix(~U[2026-12-26 00:00:00Z], :millisecond)
  @hour 3_600_000
  @now @midnight + 2 * @hour
  @peer {203, 0, 113, 5}
  @other {192, 0, 2, 1}
  @v6 {0x2001, 0xDB8, 0, 0, 0, 0, 0, 7}
  @threshold 10_485_760

  defp event(at, fields) do
    Map.merge(
      %{
        identity: :lease,
        device: "phone",
        peer: @peer,
        start: at,
        stop: at,
        protocol: 6,
        src_port: 45_000,
        port: 443,
        upload: 100,
        download: 0,
        outbound: true,
        dns?: false,
        tcp_flags: 2
      },
      fields
    )
  end

  defp series(offsets, fields \\ %{}) do
    Enum.map(offsets, &event(@now - &1 * 1000, fields))
  end

  defp detect(events, options \\ []) do
    Detector.detect(
      Detector.new(Keyword.get(options, :config, %{})),
      events,
      Keyword.get(options, :now, @now),
      Keyword.get(options, :dns, :ready)
    )
  end

  test "possible bypass needs three distinct starts over at least thirty seconds" do
    [a, b, c] = events = series([0, 10, 30])
    assert [] == detect([a, b, b, %{b | src_port: 1}])
    assert [] == detect(series([0, 15, 29]))
    assert [] == detect([a, c, %{b | start: @now - 300_001}])
    assert [] == detect([a, c, %{b | stop: @now + 1000}])

    [alert] = detect([a, %{b | protocol: 17, port: 8443}, c, c])

    assert alert == %{
             "kind" => "dns_bypass",
             "device" => "phone",
             "identity" => "lease",
             "peer" => "203.0.113.5",
             "observed_at_ms" => @now,
             "evidence" => %{"connections" => 3}
           }

    assert [alert] == detect(Enum.reverse(events))
  end

  test "missing, warming or degraded DNS and late matching evidence suppress bypass" do
    events = series([0, 10, 30])
    for state <- [:disabled, :warming, :degraded], do: assert([] == detect(events, dns: state))

    answer = event(@now - 1000, %{outbound: false, dns?: true})
    assert [] == detect([answer | events])
    assert [_] = detect([%{answer | peer: @other} | events])
    assert [_] = detect([%{answer | device: "other"} | events])
    assert [_] = detect([event(@now - 300_001, %{dns?: true}) | events])
  end

  test "identity source and lease boundaries isolate reused addresses even with identical labels" do
    [a, b, c] = series([0, 15, 30], %{identity: :ip, device: "192.0.2.10", subject: 1})
    assert [] == detect([a, b, %{c | subject: 2}])
    assert [] == detect([a, b, %{c | identity: :static}])
    assert [%{"identity" => "ip"} = alert] = detect([a, b, c, %{b | subject: 2, dns?: true}])
    refute Map.has_key?(alert, "subject")
  end

  test "only outbound TCP initiations and UDP conversations count as starts" do
    for fields <- [
          %{outbound: false},
          %{upload: 0},
          %{tcp_flags: 0},
          %{tcp_flags: 0x10},
          %{protocol: 1},
          %{port: 0},
          %{port: 53},
          %{protocol: 17, port: 123},
          %{src_port: 0}
        ] do
      assert [] == detect(series(0..100//20, fields))
    end

    assert [%{"kind" => "dns_bypass"}] = detect(series([0, 15, 30], %{tcp_flags: 0x12}))
  end

  test "asymmetric upload aggregates all ports and peers per device and checks both cutoffs" do
    a = event(@now - 1000, %{upload: div(@threshold, 2), port: 53, tcp_flags: 0})
    b = event(@now - 500, %{upload: div(@threshold, 2), peer: @v6, port: 123})
    down = event(@now, %{outbound: false, upload: 0, download: div(@threshold, 8)})
    assert [] == detect([a, %{b | upload: b.upload - 1}])
    assert [] == detect([a, b, %{down | download: down.download + 1}])
    assert [] == detect([a, %{b | device: "other"}])
    assert [] == detect([a, Map.put(b, :subject, :other)])

    [alert] = detect([down, a, b], dns: :disabled)

    assert alert == %{
             "kind" => "asymmetric_upload",
             "peer" => nil,
             "device" => "phone",
             "identity" => "lease",
             "observed_at_ms" => b.stop,
             "evidence" => %{"upload_bytes" => @threshold, "download_bytes" => down.download}
           }
  end

  test "upload threshold, integer ratio and saturated wire counters" do
    upload = event(@now, %{upload: 1000})
    down = event(@now, %{outbound: false, upload: 0, download: 500})
    policy = %{"upload_threshold_bytes" => 1000, "upload_ratio" => 2}
    assert [_] = detect([upload, down], config: policy)
    assert [] == detect([upload, %{down | download: 501}], config: policy)
    assert [] == detect([%{upload | upload: 999}], config: policy)

    max = 18_446_744_073_709_551_615
    huge = %{upload | upload: max}
    assert [%{"evidence" => %{"upload_bytes" => ^max}}] = detect([huge, %{huge | peer: @other}])
  end

  test "UTC quiet hours are half-open, wrap past midnight and reject straddling records" do
    config = %{"quiet_start_utc" => 22, "quiet_end_utc" => 6}

    for {hour, expected} <- [{-3, 0}, {-2, 1}, {0, 1}, {5, 1}, {6, 0}, {12, 0}] do
      time = @midnight + hour * @hour

      assert length(detect([event(time, %{upload: @threshold})], now: time, config: config)) ==
               expected
    end

    first = @midnight - 2 * @hour
    straddling = event(first - 1, %{stop: first + 1, upload: @threshold})
    assert [] == detect([straddling], now: first + 1, config: config)
    assert [_] = detect([straddling], now: first + 1, config: %{config | "quiet_start_utc" => 6})
  end

  test "beaconing calculates mean and population jitter independent of arrival order and DNS" do
    events = series([100, 80, 59, 40, 20, 0], %{dns?: true, peer: @v6, identity: :static})
    [alert] = detect(events)

    assert alert == %{
             "kind" => "beaconing",
             "device" => "phone",
             "identity" => "static",
             "peer" => "2001:db8::7",
             "observed_at_ms" => @now,
             "evidence" => %{
               "protocol" => "tcp",
               "port" => 443,
               "connections" => 6,
               "interval_ms" => 20_000,
               "jitter_ms" => 632
             }
           }

    assert [alert] == detect(Enum.reverse(events) ++ events, dns: :degraded)
  end

  test "short, irregular and mixed-protocol or mixed-port streams are not beacons" do
    for offsets <- [
          [0, 20, 40, 60, 80],
          0..50//10,
          [0, 24, 40, 64, 80, 100],
          [0, 25, 45, 65, 85, 105, 125, 145, 165, 185, 205, 225]
        ] do
      assert [] == detect(series(offsets), dns: :disabled)
    end

    [a | rest] = series(0..100//20)
    assert [] == detect([%{a | port: 80} | rest], dns: :disabled)
    assert [] == detect([%{a | protocol: 17} | rest], dns: :disabled)
    assert [] == detect([%{a | device: "another"} | rest], dns: :disabled)
  end

  test "contiguous UDP exports collapse and high-rate streams only use the latest 64 starts" do
    events =
      for i <- 1..10 do
        first = @now - 30_000 * i
        event(first, %{protocol: 17, stop: first + 29_001})
      end

    assert [] == detect(events ++ events)

    assert [%{"evidence" => %{"protocol" => "udp", "connections" => 64, "interval_ms" => 1000}}] =
             detect(series(0..300, %{protocol: 17, dns?: true}))
  end

  test "peer exclusions apply across all indicators and both address families" do
    config = %{"exclude_peers" => ["203.0.113.0/24", "2001:db8::/64"]}
    events = series(0..100//20, %{upload: @threshold})
    assert length(detect(events)) == 3
    assert [] == detect(events ++ [%{hd(events) | peer: @v6}], config: config)
    assert [_] = detect([%{hd(events) | peer: @other}], config: config)
  end

  test "the 24 most recent alerts have deterministic ordering even on ties" do
    events =
      for i <- 1..50, do: event(@now - div(i, 2), %{device: "host-#{i}", upload: @threshold})

    alerts = detect(events)
    assert length(alerts) == 24
    assert alerts == detect(Enum.reverse(events))
    assert hd(alerts)["observed_at_ms"] == @now
    assert List.last(alerts)["observed_at_ms"] == @now - 12
  end
end
