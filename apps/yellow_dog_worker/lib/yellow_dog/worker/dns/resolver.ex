defmodule YellowDog.Worker.Dns.Resolver do
  @moduledoc false

  alias DNS.Message
  alias DNS.Message.{Domain, EDNS0, Record}
  alias DNS.Message.Record.Data
  alias DNS.ResourceRecordType
  alias YellowDog.Worker.Dns.{Acl, Cache, Forwarder, Recursor, Views}

  @types %{
    "A" => 1,
    "NS" => 2,
    "CNAME" => 5,
    "SOA" => 6,
    "PTR" => 12,
    "MX" => 15,
    "TXT" => 16,
    "AAAA" => 28,
    "SRV" => 33,
    "SVCB" => 64,
    "HTTPS" => 65,
    "CAA" => 257
  }
  @max_cname_hops 16
  @max_udp 1232

  defp build(resources) when is_list(resources) do
    Enum.reduce_while(resources, {:ok, %{}}, fn resource, {:ok, scopes} ->
      case build_zone(resource) do
        {:ok, name, zone} ->
          view_id = resource["view_id"]

          if duplicate_zone?(scopes, view_id, name) do
            {:halt, {:error, {:duplicate_zone, name}}}
          else
            {:cont, {:ok, Map.update(scopes, view_id, %{name => zone}, &Map.put(&1, name, zone))}}
          end

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, scopes} ->
        {shared, scopes} = Map.pop(scopes, nil, %{})
        scoped = Map.new(scopes, fn {id, zones} -> {id, Map.merge(shared, zones)} end)
        {:ok, Map.put(scoped, nil, shared)}

      error ->
        error
    end
  end

  defp build(_), do: {:error, :invalid_resources}

  defp duplicate_zone?(scopes, view_id, name) do
    Enum.any?(scopes, fn {id, zones} ->
      (id == view_id or is_nil(id) or is_nil(view_id)) and is_map_key(zones, name)
    end)
  end

  @doc """
  Builds the per-service query context: authoritative zones, compiled client policy,
  forward zones (longest name first, names lowercase without the trailing dot)
  and the shared answer cache handle. `recursor_opts` are extra `Recursor.resolve/3`
  options (e.g. `root_hints`/`port` from the adapter's `:recursor_opts` start option,
  used by tests); the context cache is added at query time.
  """
  def build_context(service, resources, cache, recursor_opts \\ [])

  def build_context(%{"config" => config}, resources, cache, recursor_opts)
      when is_map(config) and is_list(recursor_opts) do
    with {:ok, zones} <- build(resources),
         {:ok, query_policy} <- query_policy(config),
         {:ok, forward_zones} <- forward_zones(Map.get(config, "forward_zones", [])) do
      {:ok,
       %{
         zones: zones,
         query_policy: query_policy,
         forward_zones: forward_zones,
         cache: cache,
         recursor_opts: recursor_opts
       }}
    end
  end

  def build_context(_, _, _, _), do: {:error, :invalid_service}

  def update_context(service, resources, old) do
    with {:ok, context} <- build_context(service, resources, old.cache, old.recursor_opts) do
      if context.forward_zones == old.forward_zones and context.query_policy == old.query_policy do
        {:ok, context}
      else
        cache = Cache.new()
        Cache.delete(old.cache)
        {:ok, %{context | cache: cache}}
      end
    end
  end

  @doc """
  Answers one wire query in the calling process. Upstream work (forwarding,
  recursion) happens here, never in the adapter process.
  """
  def reply(packet, context, transport, client_ip) when is_binary(packet) do
    try do
      query = Message.from_iodata(packet)

      case query do
        %Message{header: %{qr: 0}, qdlist: [question]} ->
          respond(query, question, context, transport, client_ip)

        _ ->
          nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  defp respond(query, question, context, transport, client_ip) do
    policy = select_policy(context.query_policy, client_ip)
    opts = Enum.filter(query.arlist, &(&1.type.value == <<41::16>>))

    result =
      cond do
        query.header.opcode.value != <<0::4>> ->
          {4, 0, 0, [], [], []}

        policy == nil or question.class.value != <<1::16>> ->
          {5, 0, 0, [], [], []}

        length(opts) > 1 ->
          {1, 0, 0, [], [], []}

        Enum.any?(opts, &(rem(div(&1.ttl, 65_536), 256) != 0)) ->
          {16, 0, 0, [], [], []}

        true ->
          query
          |> resolve(question, context, policy)
          |> recursion_available(policy)
      end

    encode(query, question, result, transport)
  end

  defp resolve(query, question, context, policy) do
    name = question.name |> to_string() |> String.downcase()
    zones = Map.get(context.zones, view_id(policy.scope), context.zones[nil])
    state = %{query: query, context: context, policy: policy, zones: zones}
    resolve_name(name, question.type.value, state, @max_cname_hops)
  end

  defp resolve_name(_name, _type, _state, 0), do: {2, 1, 0, [], [], []}

  defp resolve_name(name, <<type::16>> = wire_type, state, hops) do
    %{context: context, policy: policy, query: query, zones: zones} = state
    key = String.trim_trailing(name, ".")

    cond do
      zone = authoritative_zone(name, wire_type, zones) ->
        authoritative(zone, name, wire_type, state, hops)

      servers = forward_servers(key, context.forward_zones, view_id(policy.scope)) ->
        cache = Cache.scoped(context.cache, {:forward, policy.scope})

        upstream(cache, key, type, fn ->
          with {:ok, message} <- Forwarder.resolve(servers, key, type, []) do
            <<code::4>> = message.header.rcode.value
            {:ok, %{rcode: code, answers: message.anlist, authority: message.nslist}}
          end
        end)

      policy.recursion and query.header.rd == 1 ->
        cache = Cache.scoped(context.cache, {:recursion, policy.scope})

        upstream(cache, key, type, fn ->
          Recursor.resolve(key, type, Keyword.put(context.recursor_opts, :cache, cache))
        end)

      true ->
        {5, 0, 0, [], [], []}
    end
  end

  defp view_id({:view, id}), do: id
  defp view_id(:legacy), do: nil

  defp recursion_available(result, %{scope: :legacy}), do: result

  defp recursion_available({rcode, aa, _ra, answers, authority, additional}, %{
         recursion: recursion
       }) do
    {rcode, aa, if(recursion, do: 1, else: 0), answers, authority, additional}
  end

  defp query_policy(%{"views" => views}) do
    with {:ok, compiled} <- Views.compile(views), do: {:ok, {:views, compiled}}
  end

  defp query_policy(config) do
    with {:ok, acl} <- acl(Map.get(config, "allow_query", [])) do
      {:ok, {:legacy, acl, config["recursion"] == true}}
    end
  end

  defp select_policy({:views, views}, ip), do: Views.select(views, ip)

  defp select_policy({:legacy, acl, recursion}, ip) do
    if Acl.allowed?(acl, ip), do: %{scope: :legacy, recursion: recursion}
  end

  defp authoritative(zone, name, type, state, hops) do
    case delegation(zone, name) do
      {^name, _ns} when type == <<43::16>> ->
        # DS belongs to the parent side of a zone cut. This unsigned zone
        # therefore returns its absence with the parent's SOA.
        {0, 1, 0, [], negative_soa(zone.soa), []}

      {cut, ns} ->
        {0, 0, 0, [], ns, glue(zone, cut, ns)}

      nil ->
        authoritative_records(zone, name, type, state, hops)
    end
  end

  defp authoritative_records(zone, name, type, state, hops) do
    {records, name_exists?} = records_at(zone, name)

    case records do
      [] ->
        {if(name_exists?, do: 0, else: 3), 1, 0, [], negative_soa(zone.soa), []}

      [%{type: %{value: <<5::16>>}, data: %{data: target}} = cname]
      when type not in [<<5::16>>, <<255::16>>] ->
        target = target |> to_string() |> String.downcase()

        result =
          if not is_nil(matching_zone(target, state.zones)) or
               (state.policy.recursion and state.query.header.rd == 1) do
            resolve_name(target, type, state, hops - 1)
          else
            {0, 0, 0, [], [], []}
          end

        {rcode, _aa, ra, answers, authority, additional} = result
        answers = if rcode == 2, do: [], else: [cname | answers]
        # AA describes the original question owner, whose CNAME is local.
        {rcode, 1, ra, answers, authority, additional}

      records ->
        matching = Enum.filter(records, &(&1.type.value == type or type == <<255::16>>))
        authority = if matching == [], do: negative_soa(zone.soa), else: []
        {0, 1, 0, matching, authority, []}
    end
  end

  defp delegation(zone, name) do
    Enum.find(zone.delegations, fn {cut, _ns} -> within?(name, cut) end)
  end

  defp glue(zone, cut, ns) do
    ns
    |> Enum.map(&to_string(&1.data.data))
    |> Enum.uniq()
    |> Enum.flat_map(fn host ->
      if within?(host, zone.name) and
           (delegation(zone, host) == nil or elem(delegation(zone, host), 0) == cut) do
        zone.by_name
        |> Map.get(host, [])
        |> Enum.filter(&(&1.type.value in [<<1::16>>, <<28::16>>]))
      else
        []
      end
    end)
  end

  defp within?(name, zone), do: name == zone or String.ends_with?(name, "." <> zone)

  defp records_at(zone, name) do
    if MapSet.member?(zone.nodes, name) do
      {Map.get(zone.by_name, name, []), true}
    else
      encloser = name |> ancestors() |> Enum.find(&MapSet.member?(zone.nodes, &1))
      wildcard_records = Map.get(zone.by_name, "*." <> to_string(encloser), [])
      {Enum.map(wildcard_records, &%{&1 | name: Domain.new(name)}), wildcard_records != []}
    end
  end

  defp ancestors(name) do
    case String.split(name, ".", parts: 2) do
      [_label, "" = root] -> [root]
      [_label, parent] -> [parent | ancestors(parent)]
    end
  end

  # Forwarded and recursive answers: cache first, then the resolver; any failure
  # is SERVFAIL. Only NOERROR/NXDOMAIN results are cached.
  defp upstream(cache, key, type, resolve) do
    result =
      case cache_get(cache, key, type) do
        {:ok, cached} ->
          {:ok, cached}

        :miss ->
          with {:ok, %{rcode: rcode} = fresh} <- resolve.() do
            if rcode in [0, 3], do: cache_put(cache, key, type, fresh)
            {:ok, fresh}
          end
      end

    case result do
      {:ok, %{rcode: rcode, answers: answers, authority: authority}} ->
        {rcode, 0, 1, answers, authority, []}

      _ ->
        {2, 0, 1, [], [], []}
    end
  end

  # The cache table may be deleted by an adapter update while a handler still
  # holds the previous context; treat that as a miss / no-op.
  defp cache_get(nil, _key, _type), do: :miss

  defp cache_get(cache, key, type) do
    Cache.get(cache, key, type)
  rescue
    ArgumentError -> :miss
  end

  defp cache_put(nil, _key, _type, _result), do: :ok

  defp cache_put(cache, key, type, result) do
    Cache.put(cache, key, type, result)
  rescue
    ArgumentError -> :ok
  end

  defp encode(query, question, {rcode, aa, ra, answers, authority, additional}, transport) do
    opt = Enum.find(query.arlist, &(&1.type.value == <<41::16>>))

    header = %{
      query.header
      | qr: 1,
        aa: aa,
        tc: 0,
        ra: ra,
        ad: 0,
        rcode: DNS.Message.RCode.new(rem(rcode, 16)),
        qdcount: 1,
        ancount: length(answers),
        nscount: length(authority),
        arcount: length(additional) + if(opt, do: 1, else: 0)
    }

    edns =
      if opt, do: DNS.to_iodata(EDNS0.new({@max_udp, div(rcode, 16), 0, 0, 0, []})), else: <<>>

    message = %Message{
      header: header,
      qdlist: [question],
      anlist: answers,
      nslist: authority,
      arlist: additional
    }

    wire = DNS.to_iodata(message) <> edns

    limit = if transport == :udp, do: udp_limit(opt), else: 65_535

    if byte_size(wire) > limit do
      header = %{header | tc: 1, ancount: 0, nscount: 0, arcount: if(opt, do: 1, else: 0)}
      DNS.to_iodata(%Message{header: header, qdlist: [question]}) <> edns
    else
      wire
    end
  end

  defp udp_limit(nil), do: 512
  defp udp_limit(%{class: %{value: <<size::16>>}}), do: size |> max(512) |> min(@max_udp)

  defp forward_servers(key, forward_zones, view_id) do
    Enum.find_value(forward_zones, fn {scope, zone, servers} ->
      if (is_nil(scope) or scope == view_id) and
           (zone == "" or key == zone or String.ends_with?(key, "." <> zone)),
         do: servers
    end)
  end

  defp acl(cidrs) when is_list(cidrs) do
    Acl.compile(cidrs)
  rescue
    _ -> {:error, :invalid_allow_query}
  end

  defp acl(_), do: {:error, :invalid_allow_query}

  defp forward_zones(zones) when is_list(zones) do
    Enum.reduce_while(zones, {:ok, []}, fn
      %{"name" => name, "forwarders" => [_ | _] = forwarders} = zone, {:ok, acc}
      when is_binary(name) ->
        case forwarders(forwarders) do
          {:ok, servers} ->
            name = name |> String.downcase() |> String.trim_trailing(".")
            {:cont, {:ok, [{zone["view_id"], name, servers} | acc]}}

          error ->
            {:halt, error}
        end

      _, _ ->
        {:halt, {:error, :invalid_forward_zone}}
    end)
    |> case do
      {:ok, zones} ->
        {:ok, Enum.sort_by(zones, fn {_view, zone, _servers} -> byte_size(zone) end, :desc)}

      error ->
        error
    end
  end

  defp forward_zones(_), do: {:error, :invalid_forward_zone}

  defp forwarders(forwarders) do
    Enum.reduce_while(forwarders, {:ok, []}, fn
      %{"address" => address} = forwarder, {:ok, acc} when is_binary(address) ->
        port = Map.get(forwarder, "port", 53)

        case :inet.parse_strict_address(String.to_charlist(address)) do
          {:ok, ip} when is_integer(port) and port in 1..65_535 ->
            {:cont, {:ok, [{ip, port} | acc]}}

          _ ->
            {:halt, {:error, :invalid_forwarder}}
        end

      _, _ ->
        {:halt, {:error, :invalid_forwarder}}
    end)
    |> case do
      {:ok, servers} -> {:ok, Enum.reverse(servers)}
      error -> error
    end
  end

  defp negative_soa(records) do
    Enum.map(records, fn record ->
      {_mname, _rname, _serial, _refresh, _retry, _expire, minimum} = record.data.data
      %{record | ttl: min(record.ttl, minimum)}
    end)
  end

  # Even when the child is hosted locally, its DS is answered by the parent.
  defp authoritative_zone(name, <<43::16>>, zones) do
    zones
    |> Enum.filter(fn {_apex, zone} ->
      case delegation(zone, name) do
        {^name, _ns} -> true
        _ -> false
      end
    end)
    |> Enum.max_by(fn {apex, _zone} -> byte_size(apex) end, fn -> nil end)
    |> case do
      nil -> matching_zone(name, zones)
      {_apex, zone} -> zone
    end
  end

  defp authoritative_zone(name, _type, zones), do: matching_zone(name, zones)

  defp matching_zone(name, zones) do
    zones
    |> Enum.filter(fn {zone_name, _} ->
      name == zone_name or String.ends_with?(name, "." <> zone_name)
    end)
    |> Enum.max_by(fn {zone_name, _} -> byte_size(zone_name) end, fn -> nil end)
    |> case do
      nil -> nil
      {_, zone} -> zone
    end
  end

  defp build_zone(%{"type" => "dns_zone", "content" => %{"name" => name, "records" => records}})
       when is_binary(name) and is_list(records) do
    with {:ok, rr} <- build_records(records) do
      by_name = Enum.group_by(rr, &(&1.name |> to_string() |> String.downcase()))
      soa = Enum.filter(Map.get(by_name, name, []), &(&1.type.value == <<6::16>>))

      delegations =
        by_name
        |> Enum.flat_map(fn {owner, records} ->
          ns = Enum.filter(records, &(&1.type.value == <<2::16>>))
          if owner != name and ns != [], do: [{owner, ns}], else: []
        end)
        |> Enum.sort_by(fn {owner, _ns} -> byte_size(owner) end)

      cond do
        Enum.any?(delegations, fn {owner, _ns} -> String.starts_with?(owner, "*.") end) ->
          {:error, {:unsupported_delegation, name}}

        length(soa) != 1 ->
          {:error, {:invalid_soa, name}}

        true ->
          nodes = Map.keys(by_name) |> Enum.flat_map(&[&1 | ancestors(&1)]) |> MapSet.new()

          {:ok, name,
           %{name: name, by_name: by_name, nodes: nodes, soa: soa, delegations: delegations}}
      end
    end
  end

  defp build_zone(_), do: {:error, :unsupported_resource}

  defp build_records(records) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, acc} ->
      case build_record(record) do
        {:ok, rr} -> {:cont, {:ok, [rr | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rr} -> {:ok, Enum.reverse(rr)}
      error -> error
    end
  end

  defp build_record(%{"name" => name, "type" => type, "ttl" => ttl, "data" => data})
       when is_binary(name) and is_integer(ttl) and ttl >= 0 and ttl <= 4_294_967_295 do
    with {:ok, code} <- Map.fetch(@types, type),
         {:ok, rdata} <- build_data(type, data) do
      {:ok,
       %Record{
         name: Domain.new(name),
         type: ResourceRecordType.new(code),
         class: DNS.Class.new(1),
         ttl: ttl,
         rdlength: rdata.rdlength,
         data: rdata
       }}
    else
      _ -> {:error, {:unsupported_record, type}}
    end
  end

  defp build_record(_), do: {:error, :invalid_record}

  defp build_data("A", %{"address" => address}) do
    case :inet.parse_ipv4_address(String.to_charlist(address)) do
      {:ok, ip} -> {:ok, Data.A.new(ip)}
      _ -> {:error, :invalid_address}
    end
  end

  defp build_data("NS", %{"host" => host}), do: {:ok, Data.NS.new(host)}
  defp build_data("CNAME", %{"target" => target}), do: {:ok, Data.CNAME.new(target)}
  defp build_data("PTR", %{"target" => target}), do: {:ok, Data.PTR.new(target)}

  defp build_data("MX", %{"preference" => preference, "exchange" => exchange}),
    do: {:ok, Data.MX.new({preference, exchange})}

  defp build_data("TXT", %{"strings" => strings}), do: {:ok, Data.TXT.new(strings)}

  defp build_data("SRV", %{
         "priority" => priority,
         "weight" => weight,
         "port" => port,
         "target" => target
       }),
       do: {:ok, Data.SRV.new({priority, weight, port, target})}

  defp build_data("CAA", %{"flags" => flags, "tag" => tag, "value" => value}),
    do: {:ok, Data.CAA.new({flags, tag, value})}

  defp build_data(type, %{"priority" => priority, "target" => target, "params" => params})
       when type in ~w(SVCB HTTPS) do
    with {:ok, _canonical, wire} <- YellowDog.ConfigSpec.SvcParams.parse(params) do
      module = if type == "HTTPS", do: Data.HTTPS, else: Data.SVCB
      {:ok, module.new({priority, Domain.new(target), wire})}
    end
  end

  defp build_data("AAAA", %{"address" => address}) do
    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip} when tuple_size(ip) == 8 -> {:ok, Data.AAAA.new(ip)}
      _ -> {:error, :invalid_address}
    end
  end

  defp build_data("SOA", %{
         "mname" => mname,
         "rname" => rname,
         "serial" => serial,
         "refresh" => refresh,
         "retry" => retry,
         "expire" => expire,
         "minimum" => minimum
       }) do
    {:ok,
     Data.SOA.new({Domain.new(mname), Domain.new(rname), serial, refresh, retry, expire, minimum})}
  end

  defp build_data(_, _), do: {:error, :invalid_record_data}
end
