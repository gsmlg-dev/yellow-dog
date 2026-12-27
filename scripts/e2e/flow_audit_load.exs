# Run from the umbrella root. The exporter and the collector both bind loopback.
# MIX_ENV=test mix run --no-start scripts/e2e/flow_audit_load.exs
defmodule FlowAuditLoad do
  alias Abyss.Transport.UDP.Unicast
  alias YellowDog.Worker.FlowAudit

  @ip {127, 0, 0, 1}
  @uptime 1_000_000
  @per_packet 20

  def run do
    {:ok, _} = Application.ensure_all_started(:crypto)
    {:ok, _} = Application.ensure_all_started(:abyss)
    seconds = setting("SECONDS", 30, 1..900)
    rate = setting("PPS", 250, 1..10000)
    burst = setting("BURST", 5000, 1..100_000)
    {:ok, sender} = Unicast.open(0, ip: @ip)
    {:ok, reserve} = Unicast.open(0, ip: @ip)
    {:ok, {@ip, port}} = Unicast.sockname(reserve)
    :ok = Unicast.close(reserve)

    config = %{
      "listen_address" => "127.0.0.1",
      "port" => port,
      "exporter" => "127.0.0.1",
      "networks" => ["10.0.0.0/8", "2001:db8:1::/64"]
    }

    {:ok, pid} = FlowAudit.start_link(service: %{"id" => "load", "config" => config})

    try do
      state = :sys.get_state(pid)

      emit(:settings, %{
        otp: List.to_string(:erlang.system_info(:otp_release)),
        elixir: System.version(),
        schedulers: System.schedulers_online(),
        seconds: seconds,
        target_packets_per_second: rate,
        records_per_packet: @per_packet,
        burst: burst
      })

      base = System.system_time(:second)
      transmit(sender, port, base, 0, :template)
      await(fn -> Map.get(counters(pid), :datagrams, 0) == 1 end)
      seed_answers(state)
      true = :ets.info(state.window.dns, :size) == 8192

      emit(:before, memory(pid, state))
      next = phase(:steady, pid, state, sender, port, base, 1, {seconds, rate})
      next = phase(:burst, pid, state, sender, port, base, next, burst)
      verify_recovery(pid, state, sender, port, base, next)
      emit(:after, memory(pid, state))
    after
      Unicast.close(sender)
      GenServer.stop(pid)
    end
  end

  defp phase(label, pid, state, sender, port, base, start, profile) do
    before = counters(pid)
    {:ok, first} = Abyss.Endpoint.info(state.endpoint)
    sampler = Task.async(fn -> sample(pid, state.target, 0, 0) end)
    reader = Task.async(fn -> read_snapshots(pid, []) end)
    t = clock()
    count = send_batch(sender, port, base, start, profile, t, 0)
    elapsed = max(clock() - t, 1)
    # Allow loopback packets to arrive, then require stable drained counters.
    drained = drain(pid, state.endpoint, first.generation)
    drain_ms = clock() - t - elapsed
    send(reader.pid, :stop)
    samples = Task.await(reader, 60_000)
    send(sampler.pid, :stop)
    {peak, heap} = Task.await(sampler, 60_000)
    {:ok, last} = Abyss.Endpoint.info(state.endpoint)
    true = first.generation == last.generation
    received = last.received - first.received
    dropped = last.dropped - first.dropped
    decoded = drained.records - Map.get(before, :records, 0)
    admitted = drained.datagrams - before.datagrams
    rejected = drained.overload - before.overload
    unaccounted = received - admitted - dropped - rejected

    measurements = %{
      sent: count,
      elapsed_ms: elapsed,
      drain_ms: drain_ms,
      received: received,
      before_abyss: count - received,
      transport_drops: dropped,
      queue_rejected: rejected,
      unaccounted_after_receive: unaccounted,
      admitted: admitted,
      records: decoded,
      window_dropped: drained.window_dropped - before.window_dropped,
      observed_pending_max: peak,
      observed_process_peak_bytes: heap,
      snapshot_samples: length(samples),
      snapshot_p95_ms: percentile(samples, 95),
      snapshot_max_ms: Enum.max(samples, fn -> nil end),
      snapshots_over_1s: Enum.count(samples, &(&1 > 1000))
    }

    emit(label, Map.merge(measurements, memory(pid, state)))
    true = decoded == admitted * @per_packet and admitted > 0
    true = unaccounted == 0 and received <= count
    true = peak <= 512 and drained.pending == 0
    true = :ets.info(state.window.flows, :size) <= 16_384
    start + count
  end

  defp send_batch(socket, port, base, start, profile, t, i) do
    cond do
      is_integer(profile) and i >= profile ->
        i

      is_tuple(profile) and clock() - t >= elem(profile, 0) * 1000 ->
        i

      true ->
        if is_tuple(profile) do
          delay = t + div(i * 1000, elem(profile, 1)) - clock()
          if delay > 0, do: Process.sleep(delay)
        end

        transmit(socket, port, base, start + i, rem(i, 2048))
        send_batch(socket, port, base, start, profile, t, i + 1)
    end
  end

  defp read_snapshots(pid, times) do
    {ms, _} = snapshot(pid)

    receive do
      :stop -> [ms | times]
    after
      1000 -> read_snapshots(pid, [ms | times])
    end
  end

  defp sample(pid, {_, counter} = target, peak, heap) do
    peak = max(peak, :atomics.get(counter, 1))
    {:memory, bytes} = Process.info(pid, :memory)
    heap = max(heap, bytes)

    receive do
      :stop -> {peak, heap}
    after
      25 -> sample(pid, target, peak, heap)
    end
  end

  # Abyss counts admission drops separately from callback failures. A gap in
  # accounting must fail the balance check above, even when both queues drain.
  defp drain(pid, endpoint, generation) do
    await(fn ->
      {:ok, a} = Abyss.Endpoint.info(endpoint)
      Process.sleep(100)
      {:ok, b} = Abyss.Endpoint.info(endpoint)
      c = counters(pid)

      true = a.generation == generation and b.generation == generation

      a.received == b.received and b.received == c.transport_received and
        b.input_count == 0 and c.pending == 0
    end)

    counters(pid)
  end

  defp verify_recovery(pid, state, sender, port, base, seq) do
    expected = counters(pid).datagrams + 1

    FlowAudit.offer(
      state.target,
      {:dns, {10, 1, 1, 1}, "fresh.test.", [{{203, 0, 113, 9}, 60}],
       System.system_time(:millisecond)}
    )

    transmit(sender, port, base, seq, :fresh)
    await(fn -> counters(pid).datagrams == expected end)
    {ms, summary} = snapshot(pid)

    true =
      Enum.any?(
        summary["rows"],
        &(&1["peer"] == "203.0.113.9" and &1["flows"] == 2 and &1["domains"] == ["fresh.test"])
      )

    true = :ets.info(state.window.dns_age, :size) == :ets.info(state.window.dns, :size)
    true = FlowAudit.status(pid).ready
    emit(:recovery, %{fresh_pair_with_dns: true, snapshot_ms: ms, pending: counters(pid).pending})
  end

  defp seed_answers(state) do
    for i <- 0..8191 do
      peer = {198, 51, div(i, 256), rem(i, 256)}

      FlowAudit.offer(
        state.target,
        {:dns, {10, 1, 1, 1}, "test-#{i}.example.", [{peer, 600}],
         System.system_time(:millisecond)}
      )

      if rem(i, 256) == 255, do: counters(elem(state.target, 0))
    end

    true = counters(elem(state.target, 0)).overload == 0
  end

  # The production call has a one-second timeout. Measure completion even
  # beyond that deadline and report every overrun separately.
  defp snapshot(pid) do
    t = clock()
    summary = GenServer.call(pid, :snapshot, 60_000)
    true = length(summary["rows"]) <= 32 and length(summary["alerts"]) <= 24
    {clock() - t, summary}
  end

  defp counters(pid), do: GenServer.call(pid, :status, 60_000).counters
  defp clock, do: System.monotonic_time(:millisecond)
  defp await(fun), do: await(fun, clock() + 60_000)

  defp await(fun, deadline) do
    cond do
      fun.() ->
        :ok

      clock() > deadline ->
        raise "collector failed to drain or accept input"

      true ->
        Process.sleep(10)
        await(fun, deadline)
    end
  end

  defp memory(pid, state) do
    {:memory, bytes} = Process.info(pid, :memory)
    tables = [state.window.dns, state.window.dns_age, state.window.flows]
    words = Enum.sum_by(tables, &:ets.info(&1, :memory))

    %{
      process_bytes: bytes,
      ets_bytes: words * :erlang.system_info(:wordsize),
      flow_keys: :ets.info(state.window.flows, :size),
      dns_keys: :ets.info(state.window.dns, :size)
    }
  end

  defp percentile([], _), do: nil

  defp percentile(samples, p),
    do: Enum.at(Enum.sort(samples), ceil(length(samples) * p / 100) - 1)

  defp setting(key, default, range) do
    n = String.to_integer(System.get_env("FLOW_AUDIT_#{key}", to_string(default)))
    if n in range, do: n, else: raise("invalid #{key}")
  end

  defp emit(label, map), do: IO.puts("flow_audit_load #{label} " <> Jason.encode!(map))

  # Network-order v9 layouts from the OPNsense exporter fixture, 6 IPv4 and
  # 4 IPv6 request/reply pairs. Datagrams never leave the loopback interface.
  defp transmit(socket, port, base, seq, kind) do
    now = System.system_time(:second)
    uptime = @uptime + (now - base) * 1000

    {count, body} =
      case kind do
        :template -> {2, templates()}
        :fresh -> {2, set(256, pair(<<10, 1, 1, 1>>, <<203, 0, 113, 9>>, 44300, uptime))}
        i -> {@per_packet, sets(i, uptime)}
      end

    header = <<9::16, count::16, uptime::32, now::32, seq::32, 0::32>>
    :ok = Unicast.send(socket, @ip, port, [header, body])
  end

  defp templates do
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
      {9, 1},
      {13, 1}
    ]

    fields = for {n, len} <- common, into: <<>>, do: <<n::16, len::16>>

    <<0::16, 172::16, 256::16, 20::16, 8::16, 4::16, 12::16, 4::16, 15::16, 4::16, fields::binary,
      259::16, 20::16, 27::16, 16::16, 28::16, 16::16, 62::16, 16::16, fields::binary>>
  end

  defp sets(i, uptime) do
    v4 =
      for j <- 0..5,
          into: <<>>,
          do: pair(<<10, 1, 1, 1>>, <<198, 51, i * 6 + j::16>>, 10000 + i * 6 + j, uptime - 15000)

    v6 =
      for j <- 0..3,
          into: <<>>,
          do:
            pair(
              <<0x2001::16, 0xDB8::16, 1::16, 1::80>>,
              <<0x2001::16, 0xDB8::16, 2::16, i * 4 + j::80>>,
              20000 + i * 4 + j,
              uptime - 15000
            )

    set(256, v4) <> set(259, v6)
  end

  defp set(id, data) do
    pad = Integer.mod(-byte_size(data), 4)
    <<id::16, byte_size(data) + 4 + pad::16, data::binary, 0::size(pad)-unit(8)>>
  end

  defp pair(a, b, src, t) do
    width = byte_size(a)
    mask = if width == 4, do: 24, else: 64

    <<a::binary, b::binary, 0::size(width)-unit(8), 13::16, 3::16, 5::32, 501::32, 0::64, t::32,
      t::32, src::16, 443::16, 2, 6, 0, 0::64, mask, mask, b::binary, a::binary,
      0::size(width)-unit(8), 3::16, 13::16, 5::32, 3876::32, 0::64, t::32, t::32, 443::16,
      src::16, 18, 6, 0, 0::64, mask, mask>>
  end
end

FlowAuditLoad.run()
