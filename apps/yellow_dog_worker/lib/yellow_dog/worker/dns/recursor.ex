defmodule YellowDog.Worker.Dns.Recursor do
  @moduledoc """
  Iterative recursive resolution starting from root hints.

  Every upstream query is sent with RD=0 through `Upstream.query/4`. Referrals
  are followed using glue inside the bailiwick of the server that sent the
  referral (the zone being queried, so the root may supply any glue). Every
  glued nameserver address is kept and tried in order, failing over on timeout,
  error or lame answers; glueless NS names are resolved lazily (A, then AAAA
  with `ipv6: true`) from the closest known servers, within the same step
  budget, only when no glued server produced an answer. CNAME chains are
  followed up to `max_cname` links, and answer records that are neither the
  query name nor part of its chain (or lie outside the answering server's zone)
  are dropped.

  Options: `root_hints` (`[{ip, port}]`, default the IPv4 `RootHints` on `port`;
  IPv6 roots and AAAA glue are used only with `ipv6: true`), `port` (53),
  `cache` (`Cache.t()`: results under `{name, type}`, referral NS sets and glue
  under the separate `{name, type + 0x10000}` infrastructure keys), `max_steps`
  (64 upstream queries per resolution), `max_cname` (8), `deadline_ms` (5000).
  Exceeding any limit is `{:error, :servfail}`.
  """

  alias DNS.Message
  alias YellowDog.Worker.Dns.{Cache, RootHints, Upstream}

  @query_timeout 1_000
  @a 1
  @ns 2
  @cname 5
  @soa 6
  @aaaa 28
  # Delegation NS sets and glue are cached under type + @infra, a key space
  # (> 0xFFFF) that no client query type can reach, so they are never served
  # as answers and never overwrite authoritative data (RFC 2181 §5.4.1).
  @infra 0x10000

  @type result :: %{rcode: 0 | 3, answers: [DNS.Message.Record.t()], authority: [term()]}

  @spec resolve(String.t(), non_neg_integer(), keyword()) :: {:ok, result()} | {:error, :servfail}
  def resolve(name, type, opts \\ []) do
    port = Keyword.get(opts, :port, 53)
    ipv6 = Keyword.get(opts, :ipv6, false)

    st = %{
      roots: Keyword.get_lazy(opts, :root_hints, fn -> default_roots(port, ipv6) end),
      port: port,
      ipv6: ipv6,
      cache: Keyword.get(opts, :cache),
      max_steps: Keyword.get(opts, :max_steps, 64),
      max_cname: Keyword.get(opts, :max_cname, 8),
      active: MapSet.new(),
      steps: :counters.new(1, []),
      deadline: now() + Keyword.get(opts, :deadline_ms, 5_000)
    }

    case lookup(norm(name), type, st.max_cname, st) do
      {:ok, result} -> {:ok, result}
      _ -> {:error, :servfail}
    end
  catch
    :budget -> {:error, :servfail}
  end

  defp default_roots(port, ipv6) do
    Enum.flat_map(RootHints.servers(), fn {_name, v4, v6} ->
      if ipv6, do: [{v4, port}, {v6, port}], else: [{v4, port}]
    end)
  end

  defp lookup(name, type, cnames, st) do
    key = {name, type}

    if MapSet.member?(st.active, key) do
      {:error, :servfail}
    else
      lookup_uncached(name, type, cnames, %{st | active: MapSet.put(st.active, key)})
    end
  end

  defp lookup_uncached(name, type, cnames, st) do
    case cache_get(st.cache, name, type) do
      {:ok, cached} ->
        {:ok, cached}

      :miss ->
        {zone, servers, glueless} = closest(name, st)

        result = iterate(name, type, zone, servers, glueless, cnames, st)

        # A cached delegation may have moved while its TTL is still valid.
        result =
          if zone != "" and match?({:error, _}, result),
            do: iterate(name, type, "", st.roots, [], cnames, st),
            else: result

        with {:ok, result} <- result do
          cache_put(st.cache, name, type, result)
          {:ok, result}
        end
    end
  end

  # Deepest ancestor whose NS set and at least one server address are cached.
  # Only NS records owned by the zone count; hosts without a cached address are
  # kept as lazily resolved fallbacks.
  defp closest(_name, %{cache: nil} = st), do: {"", st.roots, []}

  defp closest(name, st) do
    name
    |> ancestors()
    |> Enum.find_value({"", st.roots, []}, fn zone ->
      with {:ok, %{answers: records}} <- cache_get(st.cache, zone, @infra + @ns),
           hosts = for(r <- records, ns_of?(r, zone), do: norm(r.data.data)),
           known = Enum.map(hosts, &{&1, cached_addresses(&1, st)}),
           [_ | _] = servers <- Enum.flat_map(known, &elem(&1, 1)) do
        {zone, servers, glueless_queue(for({host, []} <- known, do: host), st)}
      else
        _ -> nil
      end
    end)
  end

  defp ns_of?(record, zone),
    do: internet?(record) and record.type.value == <<@ns::16>> and norm(record.name) == zone

  # Glue first, then an authoritative answer for the host.
  defp cached_addresses(host, st) do
    Enum.flat_map(address_types(st), fn type ->
      Enum.find_value([@infra + type, type], [], fn key ->
        case cache_get(st.cache, host, key) do
          {:ok, %{answers: answers}} ->
            case addresses(answers, host, type, st.port) do
              [] -> nil
              servers -> servers
            end

          :miss ->
            nil
        end
      end)
    end)
  end

  # Tries `servers` in order; once all are exhausted, resolves the next
  # glueless `{host, type}` and tries its addresses.
  defp iterate(name, type, zone, servers, glueless, cnames, st) do
    result =
      Enum.reduce_while(servers, {:error, :servfail}, fn server, failure ->
        with {:ok, msg} <- query(server, name, type, st),
             outcome when outcome != :lame <- classify(msg, name, type, zone, cnames),
             {:ok, _} = result <- follow(outcome, name, type, cnames, st) do
          {:halt, result}
        else
          _ -> {:cont, failure}
        end
      end)

    case {result, glueless} do
      {{:error, _}, [{host, host_type} | rest]} ->
        servers = resolve_host(host, host_type, st)
        iterate(name, type, zone, servers, rest, cnames, st)

      _ ->
        result
    end
  end

  defp follow(outcome, name, type, cnames, st) do
    case outcome do
      {:answer, records} ->
        {:ok, %{rcode: 0, answers: records, authority: []}}

      {:negative, rcode, chain, soa} ->
        {:ok, %{rcode: rcode, answers: chain, authority: soa}}

      {:cname, chain, target, left} ->
        with {:ok, result} <- lookup(target, type, left, st) do
          {:ok, %{result | answers: chain ++ result.answers}}
        end

      {:referral, child, {_ns, hosts} = delegation, glue} ->
        glue = usable_glue(glue, st)
        cache_referral(st, child, delegation, glue)
        glued = MapSet.new(glue, &norm(&1.name))
        glueless = glueless_queue(Enum.reject(hosts, &MapSet.member?(glued, &1)), st)
        iterate(name, type, child, glue_servers(glue, st), glueless, cnames, st)

      _ ->
        {:error, :servfail}
    end
  end

  defp query({ip, port}, name, type, st) do
    remaining = st.deadline - now()
    if remaining <= 0 or :counters.get(st.steps, 1) >= st.max_steps, do: throw(:budget)
    :counters.add(st.steps, 1, 1)
    Upstream.query({ip, port}, name, type, rd: false, timeout: min(remaining, @query_timeout))
  end

  defp classify(%Message{} = msg, name, type, zone, cnames) do
    <<rcode::4>> = msg.header.rcode.value

    cond do
      rcode not in [0, 3] ->
        :lame

      msg.header.aa != 1 ->
        if msg.anlist == [] and rcode == 0, do: referral(msg, name, zone) || :lame, else: :lame

      true ->
        case walk(msg.anlist, name, type, zone, cnames, []) do
          :cname_limit ->
            :cname_limit

          {:done, records} when rcode == 0 ->
            {:answer, records}

          {:done, _records} ->
            :lame

          {:open, chain, target, left} ->
            case classify_empty(msg, rcode, target, zone) do
              {:negative, code, [], soa} -> {:negative, code, chain, soa}
              _ when chain != [] -> {:cname, chain, target, left}
              outcome -> outcome
            end
        end
    end
  end

  defp classify_empty(msg, rcode, name, zone) do
    soa =
      Enum.filter(msg.nslist, fn r ->
        owner = norm(r.name)

        internet?(r) and r.type.value == <<@soa::16>> and in_zone?(owner, zone) and
          in_zone?(name, owner)
      end)
      |> Enum.map(fn record ->
        {_, _, _, _, _, _, minimum} = record.data.data
        %{record | ttl: min(record.ttl, minimum)}
      end)

    cond do
      soa != [] ->
        {:negative, rcode, [], soa}

      rcode == 0 ->
        referral(msg, name, zone) || :lame

      true ->
        :lame
    end
  end

  # Follows the query name through CNAMEs inside one answer section. Records
  # outside the chain, or outside the answering server's zone, are ignored.
  defp walk(anlist, cur, type, zone, cnames, chain) do
    owned =
      if in_zone?(cur, zone),
        do: Enum.filter(anlist, &(internet?(&1) and norm(&1.name) == cur)),
        else: []

    case Enum.filter(owned, &(&1.type.value == <<type::16>>)) do
      [_ | _] = records ->
        {:done, chain ++ records}

      [] ->
        case Enum.find(owned, &(&1.type.value == <<@cname::16>>)) do
          nil -> {:open, chain, cur, cnames}
          _ when cnames <= 0 -> :cname_limit
          cname -> walk(anlist, norm(cname.data.data), type, zone, cnames - 1, chain ++ [cname])
        end
    end
  end

  # A referral must delegate a zone strictly below the current one that still
  # contains the query name; otherwise the server is treated as lame.
  defp referral(msg, name, zone) do
    ns =
      Enum.filter(msg.nslist, fn r ->
        owner = norm(r.name)

        internet?(r) and r.type.value == <<@ns::16>> and owner != zone and in_zone?(owner, zone) and
          in_zone?(name, owner)
      end)

    case ns do
      [] ->
        nil

      _ ->
        child = ns |> Enum.map(&norm(&1.name)) |> Enum.max_by(&byte_size/1)
        ns = Enum.filter(ns, &(norm(&1.name) == child))
        hosts = Enum.map(ns, &norm(&1.data.data))

        # Bailiwick is the responding server's zone, not the child: the root's
        # com. referral may carry glue for *.gtld-servers.net, and the com.
        # servers glue for any host under com.; glue outside `zone` is dropped.
        glue =
          Enum.filter(msg.arlist, fn r ->
            host = norm(r.name)
            internet?(r) and host in hosts and in_zone?(host, zone)
          end)

        {:referral, child, {ns, hosts}, glue}
    end
  end

  defp usable_glue(glue, st) do
    types = Enum.map(address_types(st), &<<&1::16>>)
    Enum.filter(glue, &(&1.type.value in types))
  end

  # Every usable glue address, IPv4 first, in referral order.
  defp glue_servers(glue, st) do
    Enum.flat_map(address_types(st), fn type ->
      Enum.flat_map(glue, &addresses([&1], norm(&1.name), type, st.port))
    end)
  end

  defp glueless_queue(hosts, st),
    do: for(host <- hosts, type <- address_types(st), do: {host, type})

  defp resolve_host(host, type, st) do
    case lookup(host, type, st.max_cname, st) do
      # The answers are the validated chain, so every record of `type` is the host's.
      {:ok, %{rcode: 0, answers: answers}} ->
        for r <- answers, r.type.value == <<type::16>>, do: {r.data.data, st.port}

      _ ->
        []
    end
  end

  defp addresses(records, host, type, port) do
    for r <- records,
        internet?(r),
        norm(r.name) == host,
        r.type.value == <<type::16>>,
        do: {r.data.data, port}
  end

  defp cache_referral(%{cache: nil}, _, _, _), do: :ok

  defp cache_referral(st, child, {ns, _hosts}, glue) do
    cache_put(st.cache, child, @infra + @ns, %{rcode: 0, answers: ns, authority: []})

    glue
    |> Enum.group_by(&{norm(&1.name), &1.type.value})
    |> Enum.each(fn {{host, <<type::16>>}, records} ->
      cache_put(st.cache, host, @infra + type, %{rcode: 0, answers: records, authority: []})
    end)
  end

  defp address_types(%{ipv6: true}), do: [@a, @aaaa]
  defp address_types(_), do: [@a]

  defp ancestors(name) do
    labels = String.split(name, ".", trim: true)
    for i <- 0..(length(labels) - 1)//1, do: labels |> Enum.drop(i) |> Enum.join(".")
  end

  defp in_zone?(_name, ""), do: true
  defp in_zone?(name, zone), do: name == zone or String.ends_with?(name, "." <> zone)
  defp internet?(record), do: record.class.value == <<1::16>>

  defp norm(name), do: name |> to_string() |> String.downcase() |> String.trim_trailing(".")

  defp now, do: System.monotonic_time(:millisecond)

  # The cache table may be deleted by an adapter update mid-resolution.
  defp cache_get(nil, _name, _type), do: :miss

  defp cache_get(cache, name, type) do
    Cache.get(cache, name, type)
  rescue
    ArgumentError -> :miss
  end

  defp cache_put(nil, _name, _type, _result), do: :ok

  defp cache_put(cache, name, type, result) do
    Cache.put(cache, name, type, result)
  rescue
    ArgumentError -> :ok
  end
end
