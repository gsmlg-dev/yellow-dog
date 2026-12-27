defmodule YellowDog.Worker.FlowAuditSinkholeTest do
  use ExUnit.Case, async: true

  alias DNS.Message
  alias DNS.Message.{Question, Record}
  alias YellowDog.Worker.Dns.{Cache, Log, Resolver}
  alias YellowDog.Worker.Test.FakeDnsServer

  @loopback {127, 0, 0, 1}
  @name "telemetry.example.net"
  @positive {192, 0, 2, 9}

  setup do
    table = :ets.new(:audit, [:set, :public])
    :ets.insert(table, {:observer, {self(), :atomics.new(3, [])}})
    {:ok, plan} = YellowDog.ConfigSpec.decode(File.read!("examples/flow_audit.toml"))
    config = %{"allow_query" => ["127.0.0.0/8"], "recursion" => true}
    service = %{"id" => "dns", "config" => config, :audit_table => table}
    context = build(service, plan["resources"])
    %{table: table, context: context, service: service, resources: plan["resources"]}
  end

  test "all DNS transports return a non-authoritative NXDOMAIN without address evidence", ctx do
    block(ctx.table)

    for protocol <- [:udp, :tcp, :dot, :doh, :doq], type <- [1, 28, 65, 16, 255] do
      request = query("TeLeMeTrY.Example.NET.", type)
      {reply, trace} = resolve(ctx.context, request, protocol)
      assert reply.header.id == request.header.id
      assert reply.qdlist == request.qdlist
      assert %{rcode: %{value: <<3::4>>}, aa: 0, tc: 0, ra: 1, ad: 0} = reply.header
      assert %Message{anlist: [], nslist: [], arlist: []} = reply
      assert %{reason: :sinkhole, path: [:sinkhole]} = trace.response
      refute Map.has_key?(trace, :audit)
      Log.finish(trace, :sent)
    end

    refute_received {:input, {:dns, _, _, _, _}}
    assert :ets.info(ctx.context.cache.table, :size) == 0
  end

  test "the policy masks cached answers until removal or expiry, scoped to one Worker", ctx do
    cache = Cache.scoped(ctx.context.cache, {:recursion, :legacy})
    for name <- [@name, "child." <> @name, "other-" <> @name], do: positive(cache, name)

    block(ctx.table)
    assert {_, %{response: %{reason: :sinkhole}}} = resolve(ctx.context, query(@name))
    assert_positive(ctx.context, "child." <> @name)
    assert_positive(ctx.context, "other-" <> @name)
    other = :ets.new(:other_worker, [:set])
    assert_positive(%{ctx.context | audit_table: other}, @name)

    :ets.delete(ctx.table, :sinkholes)
    assert_positive(ctx.context, @name)
    :ets.insert(ctx.table, {:sinkholes, %{@name => System.system_time(:millisecond)}})
    assert_positive(ctx.context, @name)

    :ets.delete(ctx.table)
    assert_positive(ctx.context, @name)
    assert_positive(%{ctx.context | audit_table: nil}, @name)
  end

  test "synthetic NXDOMAIN does not replace cached NODATA or its SOA", ctx do
    cache = Cache.scoped(ctx.context.cache, {:recursion, :legacy})
    soa = ctx.context.zones[nil]["example.com."].soa
    :ok = Cache.put(cache, @name, 28, %{rcode: 0, answers: [], authority: soa})

    block(ctx.table)
    assert {%{nslist: []}, %{response: %{rcode: 3}}} = resolve(ctx.context, query(@name, 28))
    :ets.insert(ctx.table, {:sinkholes, %{}})

    assert {%{nslist: [_]}, %{response: %{rcode: 0, cache: :hit}}} =
             resolve(ctx.context, query(@name, 28))
  end

  test "ACL, class, recursion and authoritative ownership are evaluated before sinkholes", ctx do
    block(ctx.table, [@name, "ns1.example.com", "missing.example.com"])

    assert {_, %{response: %{rcode: 5, reason: :acl_denied}}} =
             resolve(ctx.context, query(@name), :udp, {192, 0, 2, 7})

    assert {_, %{response: %{rcode: 5, reason: :unsupported_class}}} =
             resolve(ctx.context, query(@name, 1, 3))

    assert {_, %{response: %{rcode: 5, reason: :rd_unset}}} =
             resolve(ctx.context, Message.update_header_attr(query(@name), :rd, 0))

    context = build(put_in(ctx.service, ["config", "recursion"], false), ctx.resources)

    assert {_, %{response: %{rcode: 5, reason: :recursion_disabled}}} =
             resolve(context, query(@name))

    assert {%{anlist: [_]}, %{response: %{rcode: 0, aa: 1}}} =
             resolve(context, query("ns1.example.com"))

    assert {%{nslist: [_]}, %{response: %{rcode: 3, aa: 1}}} =
             resolve(context, query("missing.example.com"))
  end

  test "an authoritative exception applies only to clients in the owning view", ctx do
    name = "ns1.example.com"
    block(ctx.table, [name])

    view = fn id, ip ->
      rules = [%{"action" => "allow", "kind" => "networks", "networks" => [ip]}]
      %{"id" => id, "client_rules" => rules, "recursion_enabled" => true}
    end

    views = [view.("local", "127.0.0.1/32"), view.("external", "127.0.0.2/32")]
    service = put_in(ctx.service, ["config"], %{"views" => views})
    [zone] = ctx.resources
    context = build(service, [Map.put(zone, "view_id", "local")])
    assert {_, %{response: %{rcode: 0, aa: 1}}} = resolve(context, query(name))

    assert {_, %{response: %{rcode: 3, reason: :sinkhole}}} =
             resolve(context, query(name), :udp, {127, 0, 0, 2})

    assert {_, %{response: %{rcode: 5, reason: :no_matching_view}}} =
             resolve(context, query(name), :udp, {127, 0, 0, 3})
  end

  test "a policy installed during forwarding suppresses the late answer and further requests",
       ctx do
    owner = self()

    {:ok, upstream} =
      FakeDnsServer.start_link(@loopback, 0, fn query ->
        send(owner, :upstream_query)
        block(ctx.table)
        header = %{query.header | qr: 1, ra: 1, ancount: 1}
        record = Record.new(@name, 1, 1, 60, @positive)
        DNS.to_iodata(%Message{header: header, qdlist: query.qdlist, anlist: [record]})
      end)

    on_exit(fn -> if Process.alive?(upstream), do: GenServer.stop(upstream) end)

    servers = [%{"address" => "127.0.0.1", "port" => FakeDnsServer.port(upstream)}]

    config = %{
      "allow_query" => ["127.0.0.0/8"],
      "forward_zones" => [%{"name" => "example.net.", "forwarders" => servers}]
    }

    context = build(%{ctx.service | "config" => config}, [])
    assert {_, %{response: %{reason: :sinkhole}} = trace} = resolve(context, query(@name))
    refute Map.has_key?(trace, :audit)
    assert_received :upstream_query
    assert :ets.info(context.cache.table, :size) == 0
    assert {_, %{response: %{reason: :sinkhole}}} = resolve(context, query(@name))
    refute_received :upstream_query

    positive(Cache.scoped(context.cache, {:forward, :legacy}), @name)
    assert {_, %{response: %{reason: :sinkhole}}} = resolve(context, query(@name))
    :ets.delete(ctx.table, :sinkholes)
    assert_positive(context, @name)
  end

  defp build(service, resources) do
    {:ok, context} = Resolver.build_context(service, resources, Cache.new(), root_hints: [])
    context
  end

  defp block(table, names \\ [@name]) do
    expires = System.system_time(:millisecond) + 60_000
    :ets.insert(table, {:sinkholes, Map.new(names, &{&1, expires})})
  end

  defp positive(cache, name) do
    record = Record.new(name, 1, 1, 60, @positive)
    Cache.put(cache, name, 1, %{rcode: 0, answers: [record], authority: []})
  end

  defp assert_positive(context, name) do
    assert {%{anlist: [%{data: %{data: @positive}}]}, %{response: %{rcode: 0, cache: :hit}}} =
             resolve(context, query(name))
  end

  defp query(name, type \\ 1, class \\ 1),
    do: Message.new() |> Message.add_question(Question.new(name, type, class))

  defp resolve(context, request, protocol \\ :udp, ip \\ @loopback) do
    {wire, trace} = Resolver.prepare(DNS.to_iodata(request), context, protocol, ip)
    {Message.from_iodata(wire), trace}
  end
end
