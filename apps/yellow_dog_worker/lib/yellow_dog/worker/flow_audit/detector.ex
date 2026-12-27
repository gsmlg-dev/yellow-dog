defmodule YellowDog.Worker.FlowAudit.Detector do
  @moduledoc """
  Read-only indicators over one bounded five-minute snapshot. Recompute after
  attribution so that delayed DNS evidence and corrected leases can clear a
  suspicion. Inputs are one-way records from Window, in arbitrary order.
  """

  alias YellowDog.ConfigSpec
  alias YellowDog.Worker.Dns.Acl

  @window_ms 300_000
  @clock_ms 999
  @hour_ms 3_600_000
  @day_ms 24 * @hour_ms
  @max_counter 18_446_744_073_709_551_615
  @max_alerts 24
  @max_starts 64

  def new(config) do
    settings = Map.merge(ConfigSpec.flow_audit_defaults(), config)
    {:ok, excluded} = Acl.compile(settings["exclude_peers"])
    first = settings["quiet_start_utc"]
    last = settings["quiet_end_utc"]

    %{
      excluded: excluded,
      threshold: settings["upload_threshold_bytes"],
      ratio: settings["upload_ratio"],
      offset: first * @hour_ms,
      duration: Integer.mod(last - first, 24) * @hour_ms
    }
  end

  def detect(detector, events, now_ms, dns_status, dns_from \\ 0) do
    since = now_ms - @window_ms

    events
    |> Enum.filter(fn e ->
      e.start <= e.stop and e.stop >= since and e.stop <= now_ms + @clock_ms and
        (detector.excluded.rules == [] or not Acl.allowed?(detector.excluded, e.peer))
    end)
    |> Enum.group_by(&{&1.identity, &1.device, Map.get(&1, :subject)})
    |> Enum.flat_map(fn {subject, records} ->
      peers =
        records
        |> Enum.group_by(& &1.peer)
        |> Enum.flat_map(fn {peer, flows} ->
          connections(subject, peer, flows, since, dns_status, dns_from)
        end)

      upload(detector, subject, records) ++ peers
    end)
    |> Enum.sort_by(&{-&1["observed_at_ms"], &1})
    |> Enum.take(@max_alerts)
  end

  defp upload(detector, subject, records) do
    {up, down, observed} =
      Enum.reduce(records, {0, 0, 0}, fn e, {up, down, seen} = acc ->
        if quiet?(detector, e) do
          {up + e.upload, down + e.download, if(e.upload > 0, do: max(seen, e.stop), else: seen)}
        else
          acc
        end
      end)

    if up >= detector.threshold and up >= detector.ratio * down do
      evidence = %{
        "upload_bytes" => min(up, @max_counter),
        "download_bytes" => min(down, @max_counter)
      }

      [alert("asymmetric_upload", subject, nil, observed, evidence)]
    else
      []
    end
  end

  # A flow that straddles a boundary cannot be apportioned from byte totals.
  defp quiet?(%{duration: 0}, _), do: true

  defp quiet?(%{offset: offset, duration: duration}, e) do
    Integer.mod(e.start - offset, @day_ms) + (e.stop - e.start) < duration
  end

  defp connections(_, _, records, _, _, _) when length(records) < 3, do: []

  defp connections(subject, peer, records, since, dns_status, dns_from) do
    streams =
      records
      |> Enum.filter(fn e ->
        e.outbound and e.start >= since and e.upload > 0 and e.src_port in 1..65_535 and
          e.port in 1..65_535 and e.port not in [53, 123] and
          (e.protocol == 17 or (e.protocol == 6 and Bitwise.band(e.tcp_flags, 2) != 0))
      end)
      |> Enum.group_by(&{&1.protocol, &1.port})
      |> Enum.map(fn {endpoint, flows} -> {endpoint, starts(flows)} end)

    unmatched = dns_status == :ready and not Enum.any?(records, & &1.dns?)

    bypass(subject, peer, streams, unmatched, dns_from) ++
      Enum.flat_map(streams, fn {endpoint, times} -> beacon(subject, peer, endpoint, times) end)
  end

  defp bypass(_, _, _, false, _), do: []

  defp bypass(subject, peer, streams, true, dns_from) do
    times =
      streams |> Enum.flat_map(&elem(&1, 1)) |> Enum.filter(&(&1 >= dns_from)) |> Enum.uniq()

    with count when count >= 3 <- length(times),
         {first, last} when last - first >= 30_000 <- Enum.min_max(times) do
      [alert("dns_bypass", subject, peer, last, %{"connections" => count})]
    else
      _ -> []
    end
  end

  # Treat adjacent exports for the same five-tuple as a single conversation.
  # Multiple local ports reporting the same timestamp count as one start.
  defp starts(flows) do
    {_, starts} =
      flows
      |> Enum.sort_by(& &1.start)
      |> Enum.reduce({%{}, []}, fn e, {ends, starts} ->
        previous = Map.get(ends, e.src_port, -@clock_ms - 1)
        ends = Map.put(ends, e.src_port, max(previous, e.stop))

        if e.start <= previous + @clock_ms or List.first(starts) == e.start,
          do: {ends, starts},
          else: {ends, [e.start | starts]}
      end)

    starts
  end

  defp beacon(subject, peer, {protocol, port}, [latest, _, _, _, _, _ | _] = starts) do
    times = Enum.take(starts, @max_starts)
    span = latest - List.last(times)
    gaps = Enum.zip_with(times, tl(times), &-/2)
    n = length(gaps)

    # n² times population variance. Use exact integers at both cutoffs.
    dispersion = n * Enum.sum_by(gaps, &(&1 * &1)) - span * span

    if span >= 60_000 and 100 * dispersion <= span * span and
         Enum.all?(gaps, &(5 * abs(n * &1 - span) <= span)) do
      evidence = %{
        "protocol" => if(protocol == 6, do: "tcp", else: "udp"),
        "port" => port,
        "connections" => n + 1,
        "interval_ms" => round(span / n),
        "jitter_ms" => round(:math.sqrt(dispersion) / n)
      }

      [alert("beaconing", subject, peer, latest, evidence)]
    else
      []
    end
  end

  defp beacon(_, _, _, _), do: []

  defp alert(kind, {identity, device, _}, peer, observed, evidence) do
    %{
      "kind" => kind,
      "identity" => Atom.to_string(identity),
      "device" => device,
      "peer" => if(peer, do: peer |> :inet.ntoa() |> List.to_string()),
      "observed_at_ms" => observed,
      "evidence" => evidence
    }
  end
end
