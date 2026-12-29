defmodule YellowDog.Worker.Dns.Resolver do
  @moduledoc false

  alias DNS.Message
  alias DNS.Message.{Domain, EDNS0, Record}
  alias DNS.Message.Record.Data
  alias DNS.ResourceRecordType
  alias YellowDog.Worker.Dns.{Acl, Cache, Forwarder, Log, LogPolicy, Recursor, Views}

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

  def build_context(%{"config" => config} = service, resources, cache, recursor_opts)
      when is_map(config) and is_list(recursor_opts) do
    with {:ok, zones} <- build(resources),
         {:ok, query_policy} <- query_policy(config),
         {:ok, forward_zones} <- forward_zones(Map.get(config, "forward_zones", [])) do
      {:ok,
       %{
         zones: zones,
         audit_table: service[:audit_table],
         log_metadata: LogPolicy.metadata(service, Map.get(service, :log_metadata, %{})),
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
  Resolves a single DNS message in the handler. The caller finishes the trace
  once it knows the local write result. Only UDP has a datagram size limit.
  """
  def prepare(packet, context, protocol, client_ip, opts \\ []) when is_binary(packet) do
    started = System.monotonic_time(:microsecond)

    case decode(packet) do
      {:ok, query, question} ->
        trace = Log.start(context, protocol, client_ip, opts, started)
        {policy, decision, view} = select_policy(context.query_policy, client_ip)
        trace = Log.query(trace, query, question, decision, view)
        respond(query, question, context, policy, trace)

      {:error, reason} ->
        Log.reject(context, protocol, reason)
        {nil, nil}
    end
  catch
    _, _ ->
      Log.reject(context, protocol, :internal_error)
      {nil, nil}
  end

  defp decode(packet) do
    case Message.from_iodata(packet) do
      %Message{header: %{qr: 0}, qdlist: [question]} = query -> {:ok, query, question}
      _ -> {:error, :unexpected_message}
    end
  catch
    _, _ -> {:error, :malformed}
  end

  defp respond(query, question, context, policy, trace) do
    opts = Enum.filter(query.arlist, &(&1.type.value == <<41::16>>))

    {result, info} =
      cond do
        query.header.opcode.value != <<0::4>> ->
          refused(4, :unsupported_opcode)

        policy == nil ->
          refused(5, trace.query.policy)

        question.class.value != <<1::16>> ->
          refused(5, :unsupported_class)

        length(opts) > 1 ->
          refused(1, :duplicate_opt)

        Enum.any?(opts, &(rem(div(&1.ttl, 65_536), 256) != 0)) ->
          refused(16, :badvers)

        true ->
          {answer, info} = resolve(query, question, context, policy, trace)
          {recursion_available(answer, policy), info}
      end

    {wire, summary} = encode(query, question, result, trace.protocol)
    trace = Log.response(trace, Map.merge(info, summary))
    {wire, YellowDog.Worker.FlowAudit.Evidence.prepare(context[:audit_table], trace, result)}
  catch
    _, _ ->
      Log.internal_error(trace)
      {nil, Log.response(trace, %{reason: :internal_error, rcode: nil, bytes: 0})}
  end

  defp refused(code, reason), do: {{code, 0, 0, [], [], []}, %{reason: reason, path: []}}

  defp resolve(query, question, context, policy, trace) do
    name = question.name |> to_string() |> String.downcase()
    zones = Map.get(context.zones, view_id(policy.scope), context.zones[nil])
    state = %{query: query, context: context, policy: policy, zones: zones, trace: trace}
    resolve_name(name, question.type.value, state, @max_cname_hops)
  end

  defp resolve_name(_name, _type, _state, 0),
    do: {{2, 1, 0, [], [], []}, %{reason: :cname_limit, path: []}}

  defp resolve_name(name, <<type::16>> = wire_type, state, hops) do
    %{context: context, policy: policy, query: query, zones: zones, trace: trace} = state
    key = String.trim_trailing(name, ".")

    cond do
      zone = authoritative_zone(name, wire_type, zones) ->
        {answer, info} = authoritative(zone, name, wire_type, state, hops)
        path = [:authoritative | info.path]
        {answer, Map.merge(info, %{path: path, authoritative_zone: zone.name})}

      match = forward_servers(key, context.forward_zones, view_id(policy.scope)) ->
        {zone, servers} = match
        cache = Cache.scoped(context.cache, {:forward, policy.scope})
        info = %{path: [:forward], forward_zone: zone}

        upstream(context[:audit_table], cache, key, type, info, fn ->
          with {:ok, message} <-
                 Forwarder.resolve(servers, key, type, trace: trace, forward_zone: zone) do
            <<code::4>> = message.header.rcode.value
            {:ok, %{rcode: code, answers: message.anlist, authority: message.nslist}}
          end
        end)

      policy.recursion and query.header.rd == 1 ->
        cache = Cache.scoped(context.cache, {:recursion, policy.scope})

        upstream(context[:audit_table], cache, key, type, %{path: [:recursive]}, fn ->
          Recursor.resolve(
            key,
            type,
            Keyword.merge(context.recursor_opts, cache: cache, trace: trace)
          )
        end)

      true ->
        refused(5, if(policy.recursion, do: :rd_unset, else: :recursion_disabled))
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

  defp select_policy({:views, views}, ip) do
    case Views.decision(views, ip) do
      {:allow, policy} -> {policy, :allowed, view_id(policy.scope)}
      {:deny, id} -> {nil, :view_denied, id}
      :no_match -> {nil, :no_matching_view, nil}
    end
  end

  defp select_policy({:legacy, acl, recursion}, ip) do
    if Acl.allowed?(acl, ip),
      do: {%{scope: :legacy, recursion: recursion}, :allowed, nil},
      else: {nil, :acl_denied, nil}
  end

  defp authoritative(zone, name, type, state, hops) do
    case delegation(zone, name) do
      {^name, _ns} when type == <<43::16>> ->
        # DS belongs to the parent side of a zone cut. This unsigned zone
        # therefore returns its absence with the parent's SOA.
        {{0, 1, 0, [], negative_soa(zone.soa), []}, %{path: []}}

      {cut, ns} ->
        {{0, 0, 0, [], ns, glue(zone, cut, ns)}, %{path: []}}

      nil ->
        authoritative_records(zone, name, type, state, hops)
    end
  end

  defp authoritative_records(zone, name, type, state, hops) do
    {records, name_exists?} = records_at(zone, name)

    case records do
      [] ->
        {{if(name_exists?, do: 0, else: 3), 1, 0, [], negative_soa(zone.soa), []}, %{path: []}}

      [%{type: %{value: <<5::16>>}, data: %{data: target}} = cname]
      when type not in [<<5::16>>, <<255::16>>] ->
        target = target |> to_string() |> String.downcase()

        {result, info} =
          if not is_nil(matching_zone(target, state.zones)) or
               (state.policy.recursion and state.query.header.rd == 1) do
            resolve_name(target, type, state, hops - 1)
          else
            {{0, 0, 0, [], [], []}, %{path: []}}
          end

        {rcode, _aa, ra, answers, authority, additional} = result
        answers = if rcode == 2, do: [], else: [cname | answers]
        # AA describes the original question owner, whose CNAME is local.
        {{rcode, 1, ra, answers, authority, additional}, info}

      records ->
        matching = Enum.filter(records, &(&1.type.value == type or type == <<255::16>>))
        authority = if matching == [], do: negative_soa(zone.soa), else: []
        {{0, 1, 0, matching, authority, []}, %{path: []}}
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

  # Only eligible external lookups reach here. Keep the selected view's local
  # authority, delegations and refusals intact. Check again after upstream I/O
  # so a newly applied policy can suppress a reply already in flight.
  defp upstream(table, cache, key, type, info, resolve) do
    with false <- sinkholed?(table, key),
         :miss <- cache_get(cache, key, type),
         result = resolve.(),
         false <- sinkholed?(table, key) do
      case result do
        {:ok, %{rcode: code} = fresh} when code in [0, 3] -> cache_put(cache, key, type, fresh)
        _ -> :ok
      end

      upstream_reply(result, info, :miss)
    else
      true -> sinkhole()
      {:ok, _} = cached -> upstream_reply(cached, info, :hit)
    end
  end

  defp upstream_reply(
         {:ok, %{rcode: code, answers: answers, authority: authority}},
         info,
         status
       ),
       do: {{code, 0, 1, answers, authority, []}, Map.put(info, :cache, status)}

  defp upstream_reply(_, info, status),
    do: {{2, 0, 1, [], [], []}, Map.merge(info, %{cache: status, reason: :upstream_failure})}

  # The map is replaced atomically. Expiry works even when Management is
  # offline or the cleanup timer has not run yet.
  defp sinkholed?(table, key) when is_reference(table) do
    case :ets.lookup_element(table, :sinkholes, 2, nil) do
      %{^key => expires} when is_integer(expires) ->
        expires > System.system_time(:millisecond)

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  defp sinkholed?(_, _), do: false

  # No SOA or cache write. Revocation exposes the normal resolver immediately.
  defp sinkhole, do: {{3, 0, 1, [], [], []}, %{path: [:sinkhole], reason: :sinkhole}}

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

    {wire, final} =
      if byte_size(wire) > limit do
        header = %{header | tc: 1, ancount: 0, nscount: 0, arcount: if(opt, do: 1, else: 0)}
        {DNS.to_iodata(%Message{header: header, qdlist: [question]}) <> edns, header}
      else
        {wire, header}
      end

    {wire,
     %{
       aa: final.aa,
       ra: final.ra,
       tc: final.tc,
       qdcount: final.qdcount,
       ancount: final.ancount,
       nscount: final.nscount,
       arcount: final.arcount,
       rcode: rcode,
       bytes: byte_size(wire)
     }}
  end

  defp udp_limit(nil), do: 512
  defp udp_limit(%{class: %{value: <<size::16>>}}), do: size |> max(512) |> min(@max_udp)

  defp forward_servers(key, forward_zones, view_id) do
    Enum.find_value(forward_zones, fn {scope, zone, servers} ->
      if (is_nil(scope) or scope == view_id) and
           (zone == "" or key == zone or String.ends_with?(key, "." <> zone)),
         do: {zone, servers}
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
