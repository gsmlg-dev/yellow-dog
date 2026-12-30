defmodule YellowDog.Worker.FlowAudit.Window do
  @moduledoc """
  Five minutes of one-way flow counters, grouped by device and remote address.

  The calling collector owns the private ETS tables. Keep the returned window
  for its counters and replace the owner when a new binding configuration takes
  effect. A name is only a candidate from this client's answer history.

  At capacity, a new key displaces the oldest key only if its flow end or
  DNS observation is strictly newer. Equal timestamps retain existing keys
  to avoid churning counters and histories within a single export batch.
  """

  alias YellowDog.Worker.Dhcp.Identities
  alias YellowDog.Worker.Dns.Acl
  alias YellowDog.Worker.FlowAudit.{Detector, Leases}

  @window_ms 300_000
  @warmup_ms 60_000
  @grace_ms 35 * 60 * 1_000
  @day_ms 86_400_000
  @clock_ms 999
  @max_flow_keys 16_384
  @max_dns_keys 8_192
  @max_history 8
  @max_counter 18_446_744_073_709_551_615
  @domain ~r/\A[A-Za-z0-9_-]{1,63}(?:\.[A-Za-z0-9_-]{1,63})*\.?\z/

  @derive {Inspect, except: [:devices]}
  defstruct [
    :local,
    :devices,
    :since,
    :dns,
    :dns_age,
    :flows,
    :leases,
    :native,
    :detector,
    :dns_seen,
    :loss_at,
    dropped: 0,
    excluded: 0
  ]

  def new(config, now_ms) do
    {:ok, local} = Acl.compile(config["networks"])

    devices =
      Map.new(Map.get(config, "devices", %{}), fn {address, label} ->
        {:ok, ip} = :inet.parse_strict_address(String.to_charlist(address))
        {ip, label}
      end)

    %__MODULE__{
      local: local,
      devices: devices,
      leases: Leases.new(),
      detector: Detector.new(config),
      since: now_ms,
      dns: :ets.new(:answers, [:private, :set]),
      dns_age: :ets.new(:answer_age, [:private, :ordered_set]),
      flows: :ets.new(:flows, [:private, :ordered_set])
    }
  end

  def observe(window, client, name, answers, observed_ms) do
    if observed_ms >= window.since and unicast?(client) and Acl.allowed?(window.local, client) and
         is_binary(name) and byte_size(name) in 1..254 and Regex.match?(@domain, name) do
      name = name |> String.trim_trailing(".") |> String.downcase(:ascii) |> :binary.copy()

      # Keep source addresses in private ETS. Resolve both timestamps against
      # the same lease history at read time, including late lease updates.
      Enum.reduce(answers, window, fn
        {peer, ttl}, acc when is_integer(ttl) and ttl > 0 ->
          if unicast?(peer) and not Acl.allowed?(window.local, peer) do
            expires = observed_ms + min(ttl, 86_400) * 1_000

            remember(
              %{acc | dns_seen: max(acc.dns_seen || 0, observed_ms)},
              {client, peer},
              {observed_ms, expires, name}
            )
          else
            acc
          end

        _, acc ->
          acc
      end)
    else
      window
    end
  end

  defp remember(window, key, {at, _, _} = entry) do
    history = :ets.lookup_element(window.dns, key, 2, [])

    cond do
      entry in history ->
        window

      history == [] and :ets.info(window.dns, :size) >= @max_dns_keys ->
        {oldest, stale} = :ets.first(window.dns_age)

        if at > oldest do
          :ets.delete(window.dns_age, {oldest, stale})
          :ets.delete(window.dns, stale)
          put_history(window, key, [], [entry])
        end

        dropped(loss(window, at))

      true ->
        newest =
          if history == [] or entry > hd(history),
            do: [entry | history],
            else: Enum.sort([entry | history], :desc)

        if length(newest) > @max_history do
          put_history(window, key, history, Enum.take(newest, @max_history))
          dropped(window)
        else
          put_history(window, key, history, newest)
          window
        end
    end
  end

  # Exactly one age key per DNS history. A short TTL can expire before an
  # older long-lived answer, so pruning can move this key backwards too.
  defp put_history(window, key, previous, entries) do
    old = newest_at(previous)
    new = newest_at(entries)

    if old != new do
      if old, do: :ets.delete(window.dns_age, {old, key})
      if new, do: :ets.insert(window.dns_age, {{new, key}})
    end

    if entries == [],
      do: :ets.delete(window.dns, key),
      else: :ets.insert(window.dns, {key, entries})
  end

  defp newest_at([]), do: nil
  defp newest_at([{at, _, _} | _]), do: at

  def ingest(window, records, now_ms) do
    Enum.reduce(records, window, &add(&2, &1, now_ms))
  end

  defp add(
         window,
         %{
           started_at_ms: first,
           ended_at_ms: last,
           exported_at_ms: export,
           bytes: bytes,
           src_ip: src,
           dst_ip: dst
         } = record,
         now
       )
       when is_integer(first) and is_integer(last) and is_integer(export) and
              first >= 0 and first <= last and last <= export and export <= now + @clock_ms and
              last - first <= @day_ms and is_integer(bytes) and bytes in 0..@max_counter do
    if last >= now - @window_ms and unicast?(src) and unicast?(dst) and
         tuple_size(src) == tuple_size(dst) do
      case {Acl.allowed?(window.local, src), Acl.allowed?(window.local, dst)} do
        {true, false} -> increment(window, record, true)
        {false, true} -> increment(window, record, false)
        _ -> excluded(window)
      end
    else
      excluded(window)
    end
  end

  defp add(window, _, _), do: dropped(window)

  defp increment(window, r, outbound) do
    {client, peer, local_port, port} =
      if outbound,
        do: {r.src_ip, r.dst_ip, r[:src_port] || 0, r[:dst_port] || 0},
        else: {r.dst_ip, r.src_ip, r[:dst_port] || 0, r[:src_port] || 0}

    key =
      {r.ended_at_ms, r.started_at_ms, client, peer, local_port, port, r[:protocol] || 0,
       r[:tcp_flags] || 0, outbound}

    if :ets.info(window.flows, :size) < @max_flow_keys or :ets.member(window.flows, key) do
      :ets.update_counter(window.flows, key, [{2, r.bytes}, {3, 1}], {key, 0, 0})
      window
    else
      oldest = :ets.first(window.flows)

      if r.ended_at_ms > elem(oldest, 0) do
        :ets.delete(window.flows, oldest)
        :ets.insert(window.flows, {key, r.bytes, 1})
      end

      dropped(loss(window, r.exported_at_ms))
    end
  end

  def loss(window, t), do: %{window | loss_at: max(window.loss_at || 0, t)}

  defp unicast?({first, _, _, _} = ip), do: first in 1..223 and :inet.is_ipv4_address(ip)
  defp unicast?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp unicast?({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: false

  defp unicast?({first, _, _, _, _, _, _, _} = ip),
    do: first < 0xFF00 and :inet.is_ipv6_address(ip)

  defp unicast?(_), do: false

  defp dropped(window), do: %{window | dropped: min(window.dropped + 1, @max_counter)}
  defp excluded(window), do: %{window | excluded: min(window.excluded + 1, @max_counter)}

  @doc "Expire old flow ends and keep DNS history through the exporter delay."
  def prune(window, now_ms) do
    :ets.select_delete(window.flows, [
      {{{:"$1", :_, :_, :_, :_, :_, :_, :_, :_}, :_, :_}, [{:<, :"$1", now_ms - @window_ms}],
       [true]}
    ])

    :ets.foldl(
      fn {key, entries}, _ ->
        case Enum.reject(entries, fn {_, expiry, _} -> expiry + @grace_ms < now_ms end) do
          ^entries -> :ok
          remaining -> put_history(window, key, entries, remaining)
        end
      end,
      :ok,
      window.dns
    )

    %{window | leases: Leases.prune(window.leases, now_ms)}
  end

  def replace_leases(window, rows, t) do
    with {:ok, leases} <- Leases.replace(window.leases, rows, window.local, t),
         do: {:ok, %{window | leases: leases}}
  end

  def snapshot(window, now_ms), do: snapshot(window, now_ms, :disabled)

  def snapshot(window, now_ms, dns_provider) do
    {dns_status, covered_since} = coverage(window, dns_provider, now_ms)
    # With no identity history the ETS keys already match the lookup scope.
    # Reindex only when a label or lease could join or split addresses.
    answers =
      if is_nil(window.native) and map_size(window.devices) == 0 and Leases.empty?(window.leases),
        do: :direct,
        else: index_answers(window)

    {groups, events, _labels} =
      :ets.foldl(
        fn
          {{last, first, client, peer, local_port, port, protocol, flags, outbound}, bytes, count},
          {groups, events, labels}
          when last >= now_ms - @window_ms and last <= now_ms + @clock_ms ->
            subject = subject(window, client, first)
            {identity, device, labels} = display(subject, client, labels)

            history =
              case answers do
                :direct -> :ets.lookup_element(window.dns, {client, peer}, 2, [])
                index -> Map.get(index, {subject, peer}, [])
              end

            names = candidates(history, first)
            {up, down} = if outbound, do: {bytes, 0}, else: {0, bytes}
            group = {last, up, down, count, names}
            key = {device, peer, identity, subject}

            event = %{
              subject: subject,
              identity: identity,
              device: device,
              peer: peer,
              port: port,
              protocol: protocol,
              tcp_flags: flags,
              src_port: local_port,
              outbound: outbound,
              start: first,
              stop: last,
              upload: up,
              download: down,
              # A saturated history may have lost a still-valid answer.
              dns?: names != [] or length(history) >= @max_history
            }

            {Map.update(groups, key, group, &merge(&1, group)), [event | events], labels}

          _, acc ->
            acc
        end,
        {%{}, [], %{}},
        window.flows
      )

    rows =
      groups
      |> Enum.sort_by(fn {key, {last, up, down, _, _}} -> {-last, -(up + down), key} end)
      |> Enum.take(32)
      |> Enum.map(&row/1)

    # Analyze the full window before any UI limits. This allows a device with
    # many small destinations to trigger a device-wide upload indicator.
    alerts = Detector.detect(window.detector, events, now_ms, dns_status, covered_since)

    %{
      rows: rows,
      alerts: alerts,
      dns_status: dns_status,
      dropped: window.dropped,
      excluded: window.excluded
    }
  end

  @doc false
  def dns_status(window, provider, now), do: elem(coverage(window, provider, now), 0)

  # Check the private window directly. A busy LAN can push a test pair out
  # of the top 32. Never combine proof from different clients or ports.
  @doc false
  def probe(_, nil, _), do: :not_requested

  def probe(w, %{client: client, peer: peer, port: port, domain: name, since_ms: since}, now) do
    cond do
      (now - since) not in 0..@window_ms or since < w.since ->
        :invalid_baseline

      not Acl.allowed?(w.local, client) or Acl.allowed?(w.local, peer) ->
        :wrong_network

      true ->
        history = :ets.lookup_element(w.dns, {client, peer}, 2, [])

        {starts, replies} =
          :ets.foldl(
            fn
              {{_, first, ^client, ^peer, src, ^port, 6, flags, outbound}, bytes, _}, {up, down}
              when first >= since and first <= now + @clock_ms and src > 0 and bytes > 0 and
                     Bitwise.band(flags, 2) == 2 and (outbound or Bitwise.band(flags, 16) == 16) ->
                owner = subject(w, client, first)

                if outbound,
                  do: {[{owner, src, first} | up], down},
                  else: {up, MapSet.put(down, {owner, src, div(first, 1000)})}

              _, acc ->
                acc
            end,
            {[], MapSet.new()},
            w.flows
          )

        # Pair SYN and SYN+ACK starts near each other. The sender's wall
        # clock is in seconds and the controlled client times out after 3s.
        pairs =
          for {owner, src, first} <- starts,
              second = div(first, 1000),
              Enum.any?((second - 1)..(second + 4), &MapSet.member?(replies, {owner, src, &1})) do
            if Enum.any?(history, fn {at, expiry, domain} ->
                 domain == name and at >= since and at <= first + @clock_ms and
                   first < expiry and subject(w, client, at) == owner
               end),
               do: elem(owner, 0),
               else: :unresolved
          end

        probe_result(pairs, starts != [] or MapSet.size(replies) > 0)
    end
  end

  defp probe_result(pairs, seen?) do
    cond do
      :lease in pairs -> :matched_lease
      :static in pairs -> :matched_static
      :ip in pairs -> :matched_ip
      pairs != [] -> :no_matching_dns
      seen? -> :unpaired
      true -> :no_flow
    end
  end

  defp coverage(w, :disabled, _), do: {:disabled, w.since}
  defp coverage(w, :degraded, _), do: {:degraded, w.since}

  defp coverage(w, {:running, started}, now) do
    since = max(w.since, started)

    status =
      cond do
        w.loss_at != nil and w.loss_at >= now - @window_ms -> :degraded
        now < since + @warmup_ms -> :warming
        w.dns_seen == nil or w.dns_seen < max(since, now - @window_ms) -> :degraded
        true -> :ready
      end

    {status, since + @warmup_ms}
  end

  defp subject(w, client, at) do
    case w.devices[client] do
      nil when is_map(w.native) -> Identities.scope(w.native, client, at)
      nil -> Leases.scope(w.leases, client, at)
      label when at + @clock_ms >= w.since -> {:static, label}
      _ -> {:before, client}
    end
  end

  defp display({source, label}, _, labels) when source in [:static, :lease],
    do: {source, label, labels}

  # Format repeated IPs once per snapshot, without caching their lease owner.
  defp display(_, client, labels) do
    case labels do
      %{^client => label} ->
        {:ip, label, labels}

      _ ->
        label = address(client)
        {:ip, label, Map.put(labels, client, label)}
    end
  end

  defp index_answers(window) do
    :ets.foldl(
      fn {{client, peer}, entries}, acc ->
        Enum.reduce(entries, acc, fn {at, _, _} = entry, index ->
          key = {subject(window, client, at), peer}
          Map.update(index, key, [entry], &[entry | &1])
        end)
      end,
      %{},
      window.dns
    )
    |> Map.new(fn {key, entries} ->
      # Bound lookup cost even for many addresses sharing one identity.
      {key,
       if(length(entries) > @max_history,
         do: entries |> Enum.sort(:desc) |> Enum.take(@max_history),
         else: entries
       )}
    end)
  end

  # Export wall time has second precision. Never extend a DNS TTL or a
  # dynamic binding across an address handover to compensate for rounding.
  defp candidates(history, first) do
    for {at, expiry, name} <- history,
        at <= first + @clock_ms and first < expiry do
      {at, name}
    end
    |> newest_names()
  end

  defp merge({t1, u1, d1, n1, a}, {t2, u2, d2, n2, b}) do
    {max(t1, t2), u1 + u2, d1 + d2, n1 + n2, newest_names(a ++ b)}
  end

  defp newest_names([]), do: []
  defp newest_names([_] = names), do: names

  defp newest_names(names) do
    names |> Enum.sort(:desc) |> Enum.uniq_by(&elem(&1, 1)) |> Enum.take(3)
  end

  defp row({{device, peer, identity, _}, {last, up, down, flows, names}}) do
    %{
      "device" => device,
      "identity" => Atom.to_string(identity),
      "peer" => address(peer),
      "domains" => Enum.map(names, &elem(&1, 1)),
      "upload_bytes" => min(up, @max_counter),
      "download_bytes" => min(down, @max_counter),
      "flows" => min(flows, @max_counter),
      "last_seen_ms" => last
    }
  end

  defp address(ip), do: ip |> :inet.ntoa() |> List.to_string()
end
