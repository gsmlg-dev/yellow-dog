defmodule YellowDog.Worker.FlowAudit.NetFlowV9 do
  @moduledoc """
  Pure NetFlow v9 decoder for OPNsense ng_netflow (RFC 3954).

  Pass one cache per collector and the receiving clock in milliseconds. A template
  belongs to the exporter address and Source ID. A record is unidirectional:
  IN_BYTES and IN_PKTS are its counters, even on traffic toward a local client.
  The caller classifies direction. No datagrams or payload slices are retained.
  """

  @max_domains 32
  @recent_packets 32
  @max_templates 64
  @max_fields 128
  @ttl_ms 30 * 60 * 1000
  @modulus 4_294_967_296

  # A template compiles to offsets for just the fields used by FlowAudit.
  @fields %{
    1 => {:bytes, [4, 8]},
    2 => {:packets, [4, 8]},
    4 => {:protocol, [1]},
    6 => {:tcp_flags, [1, 2]},
    7 => {:src_port, [2]},
    8 => {:src_ip, [4]},
    10 => {:input_if, [2, 4]},
    11 => {:dst_port, [2]},
    12 => {:dst_ip, [4]},
    14 => {:output_if, [2, 4]},
    21 => {:ended_at_ms, [4]},
    22 => {:started_at_ms, [4]},
    27 => {:src_ip, [16]},
    28 => {:dst_ip, [16]}
  }
  @defaults %{src_port: 0, dst_port: 0, input_if: 0, output_if: 0, tcp_flags: 0}

  @opaque t :: %{{:inet.ip_address(), non_neg_integer()} => map()}

  @spec new() :: t()
  def new, do: %{}

  @doc "Count current templates without exposing exporter addresses or Source IDs."
  def live_templates(cache, now) do
    Enum.sum_by(cache, fn {_, domain} ->
      Enum.count(domain.templates, fn {_, template} -> template.expires > now end)
    end)
  end

  @doc """
  Returns the updated cache, records in wire order and diagnostic increments.
  Malformed framing invalidates the whole datagram. A missing template only
  discards its own data set. A later template cannot revive discarded data.
  """
  @spec decode(t(), :inet.ip_address(), binary(), integer()) ::
          {t(), [map()], %{optional(atom()) => pos_integer()}}
  # Do not let a bad exporter clock poison the domain's template watermark.
  def decode(cache, _, <<9::16, _::48, seconds::32, _::binary>>, now_ms)
      when seconds * 1_000 > now_ms + 999,
      do: {cache, [], %{future_packet: 1}}

  def decode(
        cache,
        exporter,
        <<9::16, count::16, uptime::32, seconds::32, seq::32, source::32, sets::binary>> = packet,
        now_ms
      )
      when count > 0 and byte_size(sets) in 5..65_515 do
    key = {exporter, source}
    header = %{uptime: uptime, exported_at_ms: seconds * 1000, seq: seq, now: now_ms}
    live = prune(cache, key, now_ms)

    with {:ok, templates, counters} <- resume(live, key, header),
         ctx = %{
           header: header,
           templates: templates,
           counters: counters,
           records: [],
           left: count
         },
         {:ok, ctx} <- read_sets(sets, ctx),
         {:ok, recent} <- recent_packets(live[key], ctx, packet) do
      ctx = put_in(ctx, [:header, :recent], recent)
      {save(live, key, ctx), Enum.reverse(ctx.records), ctx.counters}
    else
      {:error, reason} -> {cache, [], %{reason => 1}}
    end
  end

  def decode(cache, _, _, _), do: {cache, [], %{invalid_packet: 1}}

  # Count an exact UDP retransmission only once. Hash accepted data packets
  # including their header, never just sequence numbers shared across interfaces.
  # Keep no payload and do not suppress a retry of previously undecodable data.
  defp recent_packets(prev, ctx, packet) do
    recent =
      if prev && ctx.header.now - prev.now < @ttl_ms && is_nil(ctx.counters[:restarts]),
        do: prev.recent,
        else: []

    if ctx.records == [] do
      {:ok, recent}
    else
      digest = :crypto.hash(:sha256, packet)

      if digest in recent,
        do: {:error, :duplicate_packet},
        else: {:ok, [digest | Enum.take(recent, @recent_packets - 1)]}
    end
  end

  # Unknown data arriving before the very first template must not reserve a
  # domain or make that template appear stale when UDP delivery is reordered.
  defp save(cache, key, %{templates: templates})
       when map_size(templates) == 0 and not is_map_key(cache, key),
       do: cache

  defp save(cache, key, ctx),
    do: Map.put(cache, key, Map.put(ctx.header, :templates, ctx.templates))

  defp prune(cache, key, now)
       when map_size(cache) >= @max_domains and not is_map_key(cache, key) do
    Map.reject(cache, fn {_, domain} -> now - domain.now >= @ttl_ms end)
  end

  defp prune(cache, _, _), do: cache

  # Different interface collectors may share a FIB (Source ID) and have distinct
  # sequence counters. Gaps are advisory, never a basis for discarding duplicates.
  defp resume(cache, key, h) do
    case Map.fetch(cache, key) do
      :error when map_size(cache) >= @max_domains -> {:error, :capacity}
      :error -> {:ok, %{}, %{}}
      {:ok, prev} -> advance(prev, h)
    end
  end

  defp advance(prev, h) do
    wall_delta = h.exported_at_ms - prev.exported_at_ms
    uptime_delta = Integer.mod(h.uptime - prev.uptime, @modulus)

    cond do
      h.now - prev.now >= @ttl_ms ->
        {:ok, %{}, expired(%{}, map_size(prev.templates))}

      wall_delta < 0 or (wall_delta == 0 and (prev.uptime - h.uptime) in 1..1_000) ->
        # A reordered datagram may have the same wall second and an earlier
        # uptime. Do not let it redefine a newer template or simulate a reboot.
        {:error, :stale_packet}

      h.uptime < prev.uptime and uptime_delta > wall_delta + 2_000 ->
        {:ok, %{}, %{restarts: 1}}

      true ->
        counters =
          case Integer.mod(h.seq - prev.seq, @modulus) do
            1 -> %{}
            n when n in 2..2_147_483_647 -> %{sequence_gap: 1}
            _ -> %{out_of_order: 1}
          end

        templates = Map.reject(prev.templates, fn {_, t} -> h.now >= t.expires end)
        {:ok, templates, expired(counters, map_size(prev.templates) - map_size(templates))}
    end
  end

  defp expired(stats, 0), do: stats
  defp expired(stats, n), do: Map.put(stats, :expired_template, n)

  defp read_sets(_, %{left: left}) when left < 0, do: {:error, :invalid_packet}
  defp read_sets(<<>>, %{left: 0} = ctx), do: {:ok, ctx}
  defp read_sets(<<>>, %{partial: true} = ctx), do: {:ok, ctx}

  defp read_sets(<<id::16, len::16, data::binary-size(len - 4), tail::binary>>, ctx)
       when len > 4 do
    with {:ok, next} <- read_set(id, data, ctx), do: read_sets(tail, next)
  end

  defp read_sets(_, _), do: {:error, :invalid_packet}

  defp read_set(0, data, ctx), do: read_templates(data, ctx)
  defp read_set(1, data, ctx) when byte_size(data) >= 6, do: read_options(data, ctx)
  defp read_set(1, _, _), do: {:error, :invalid_packet}
  defp read_set(id, _, ctx) when id < 256, do: skip(ctx, :skipped_set)

  defp read_set(id, data, ctx) do
    case Map.fetch(ctx.templates, id) do
      :error -> skip(ctx, :missing_template)
      {:ok, template} when byte_size(data) >= template.size -> read_records(data, template, ctx)
      _ -> {:error, :invalid_packet}
    end
  end

  # Count at least one record per skipped set. The exact number is unknown.
  defp skip(ctx, reason), do: {:ok, ctx |> consume() |> bump(reason) |> Map.put(:partial, true)}

  defp bump(ctx, reason) do
    %{ctx | counters: Map.update(ctx.counters, reason, 1, &(&1 + 1))}
  end

  defp consume(ctx), do: %{ctx | left: ctx.left - 1}

  # Options share the same template ID space. Never keep decoding one as a flow.
  defp read_options(
         <<id::16, scope::16, fields::16, _::binary-size(scope + fields), rest::binary>>,
         ctx
       )
       when id >= 256 and rem(scope, 4) == 0 and rem(fields, 4) == 0 do
    ctx = %{ctx | templates: Map.delete(ctx.templates, id)}
    read_options(rest, ctx |> consume() |> bump(:skipped_set))
  end

  defp read_options(pad, ctx), do: padding(pad, ctx)

  defp read_templates(<<id::16, n::16, spec::binary-size(n * 4), rest::binary>>, ctx)
       when id >= 256 and n in 1..@max_fields do
    with {:ok, ctx} <- install(id, compile_fields(spec, 0, %{}), consume(ctx)) do
      read_templates(rest, ctx)
    end
  end

  defp read_templates(<<>>, ctx), do: {:ok, ctx}
  defp read_templates(_, _), do: {:error, :invalid_packet}

  defp install(_, :invalid, _), do: {:error, :invalid_packet}

  defp install(id, :unsupported, ctx) do
    {:ok, bump(%{ctx | templates: Map.delete(ctx.templates, id)}, :unsupported_template)}
  end

  defp install(id, template, ctx) do
    if map_size(ctx.templates) < @max_templates or Map.has_key?(ctx.templates, id) do
      entry = Map.put(template, :expires, ctx.header.now + @ttl_ms)
      {:ok, %{ctx | templates: Map.put(ctx.templates, id, entry)}}
    else
      {:ok, bump(ctx, :capacity)}
    end
  end

  defp compile_fields(<<_::16, 0::16, _::binary>>, _, _), do: :invalid

  defp compile_fields(<<id::16, size::16, rest::binary>>, offset, fields) do
    case @fields[id] do
      nil ->
        compile_fields(rest, offset + size, fields)

      {key, sizes} ->
        if size in sizes and not is_map_key(fields, key) do
          compile_fields(rest, offset + size, Map.put(fields, key, {offset, size}))
        else
          :unsupported
        end
    end
  end

  defp compile_fields(
         <<>>,
         width,
         %{
           src_ip: {_, size},
           dst_ip: {_, size},
           bytes: _,
           packets: _,
           protocol: _,
           started_at_ms: _,
           ended_at_ms: _
         } = fields
       )
       when width <= 65_511 do
    %{size: width, fields: Map.to_list(fields)}
  end

  defp compile_fields(<<>>, _, _), do: :unsupported

  defp read_records(data, %{size: size} = template, ctx) when byte_size(data) >= size do
    <<record::binary-size(size), rest::binary>> = data

    fields =
      Enum.reduce(template.fields, @defaults, fn {name, {at, len}}, acc ->
        Map.put(acc, name, value(name, binary_part(record, at, len)))
      end)

    %{uptime: uptime, exported_at_ms: exported} = ctx.header
    first = Integer.mod(uptime - fields.started_at_ms, @modulus)
    last = Integer.mod(uptime - fields.ended_at_ms, @modulus)

    if last <= first and first <= 2_147_483_647 do
      flow =
        Map.merge(fields, %{
          started_at_ms: exported - first,
          ended_at_ms: exported - last,
          exported_at_ms: exported
        })

      next = consume(%{ctx | records: [flow | ctx.records]})
      read_records(rest, template, next)
    else
      {:error, :invalid_packet}
    end
  end

  defp read_records(rest, _, ctx), do: padding(rest, ctx)

  defp padding(pad, ctx) when pad in [<<>>, <<0>>, <<0, 0>>, <<0, 0, 0>>], do: {:ok, ctx}
  defp padding(_, _), do: {:error, :invalid_packet}

  defp value(key, <<a, b, c, d>>) when key in [:src_ip, :dst_ip], do: {a, b, c, d}

  defp value(key, <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>)
       when key in [:src_ip, :dst_ip],
       do: {a, b, c, d, e, f, g, h}

  defp value(_, raw), do: :binary.decode_unsigned(raw)
end
