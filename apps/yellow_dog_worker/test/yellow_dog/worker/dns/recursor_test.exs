defmodule YellowDog.Worker.Dns.RecursorTest do
  use ExUnit.Case, async: false

  import YellowDog.Worker.Test.DnsLogHelpers

  alias DNS.Message
  alias DNS.Message.{Domain, Record}
  alias YellowDog.Worker.Dns.{Cache, Log, Recursor, RootHints}
  alias YellowDog.Worker.Test.FakeDnsServer

  @root {127, 0, 0, 10}
  @tld {127, 0, 0, 11}
  @leaf {127, 0, 0, 12}
  @evil {127, 0, 0, 66}
  @dead {127, 0, 0, 13}

  @https {1, Domain.new("."), <<0, 1, 0, 3, 2, 104, 50>>}

  # A fake three-level hierarchy on one shared port:
  #   127.0.0.10  root      -> refers test. to ns.test (glue 127.0.0.11)
  #   127.0.0.11  test.     -> refers example.test (in-zone glue + out-of-bailiwick ns.evil. glue),
  #                            bad.test (only the out-of-bailiwick ns.evil. glue),
  #                            noglue.test (NS ns.other.test, no glue), ping.test <-> pong.test,
  #                            sib.test (glue for ns.example.test, outside the child zone),
  #                            multi.test (glue: dead ns1, live ns2, dead ns3),
  #                            mixed.test (dead glued NS, then glueless ns.other.test);
  #                            authoritative for other.test and loop.test
  #   127.0.0.12  example.test., noglue.test., sib.test., multi.test. and mixed.test.
  #   127.0.0.13  drops every query (a dead nameserver)
  #   127.0.0.66  must never be queried
  setup do
    port = start_hierarchy(self(), 5)
    %{opts: [root_hints: [{@root, port}], port: port]}
  end

  # All four servers share one port; if the root's port is taken on another
  # loopback address, start over on a new port.
  defp start_hierarchy(test, attempts) do
    {:ok, root} = FakeDnsServer.start_link(@root, 0, recorder(test, @root, &root/1))
    port = FakeDnsServer.port(root)

    started =
      [{@tld, &tld/1}, {@leaf, &leaf/1}, {@evil, &evil/1}, {@dead, fn _ -> :drop end}]
      |> Enum.reduce_while([], fn
        {ip, handler}, acc ->
          case FakeDnsServer.start(ip, port, recorder(test, ip, handler)) do
            {:ok, pid} -> {:cont, [pid | acc]}
            {:error, _} -> {:halt, {:error, acc}}
          end
      end)

    case started do
      {:error, pids} when attempts > 1 ->
        Enum.each([root | pids], &GenServer.stop/1)
        start_hierarchy(test, attempts - 1)

      pids when is_list(pids) ->
        Enum.each(pids, &Process.link/1)
        port
    end
  end

  test "www.example.test A is resolved through root, test. and example.test.", %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [answer], authority: []}} =
             Recursor.resolve("www.example.test", 1, opts)

    assert to_string(answer.name) == "www.example.test."
    assert answer.data.data == {192, 0, 2, 80}
    assert Enum.map(queries(), fn {ip, _, _, _} -> ip end) == [@root, @tld, @leaf]
  end

  test "a CNAME whose target is in the same answer returns [CNAME, A]", %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [cname, a]}} =
             Recursor.resolve("alias.example.test", 1, opts)

    assert cname.type.value == <<5::16>>
    assert to_string(cname.data) =~ "www.example.test"
    assert a.data.data == {192, 0, 2, 80}
    assert_rd_zero()
  end

  test "a CNAME whose target is elsewhere is re-resolved and the chain is returned in order",
       %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [cname, a]}} =
             Recursor.resolve("chain.example.test", 1, opts)

    assert cname.type.value == <<5::16>>
    assert to_string(a.name) == "www.noglue.test."
    assert a.data.data == {192, 0, 2, 81}
    assert_rd_zero()
  end

  test "CNAME and glueless lookups share the request and count only real transports",
       %{opts: opts} do
    enable_dns_log()
    trace = trace()

    assert {:ok, _} = Recursor.resolve("chain.example.test", 1, [trace: trace] ++ opts)
    sent = assert_rd_zero()

    events =
      await_dns_events(
        &(&1[:request_id] == trace.request_id and &1.event in [:attempt, :ns_lookup, :cname]),
        length(sent) + 2
      )

    assert Enum.all?(events, &(&1.category == :recursive))

    assert Enum.map(Enum.filter(events, &(&1.event == :attempt)), & &1.attempt) ==
             Enum.to_list(1..length(sent))

    assert [
             %{event: :cname, qname: "www.noglue.test"},
             %{event: :ns_lookup, qname: "ns.other.test", qtype: 1}
           ] = Enum.reject(events, &(&1.event == :attempt))
  end

  test "detailed recursion still hides CNAME targets and NS names unless enabled", %{opts: opts} do
    enable_dns_log(%{reveal_names: false})
    trace = trace()
    assert {:ok, _} = Recursor.resolve("chain.example.test", 1, [trace: trace] ++ opts)

    assert [
             %{event: :cname, qname: :redacted, zone: :redacted},
             %{event: :ns_lookup, qname: :redacted, zone: :redacted}
           ] =
             await_dns_events(
               &(&1[:request_id] == trace.request_id and &1.event in [:ns_lookup, :cname]),
               2
             )
  end

  test "a missing name is NXDOMAIN with the zone SOA in authority", %{opts: opts} do
    assert {:ok, %{rcode: 3, answers: [], authority: [soa]}} =
             Recursor.resolve("missing.example.test", 1, opts)

    assert soa.type.value == <<6::16>>
    assert to_string(soa.name) == "example.test."
    assert_rd_zero()
  end

  test "NODATA is NOERROR with no answers and the zone SOA", %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [], authority: [soa]}} =
             Recursor.resolve("www.example.test", 28, opts)

    assert soa.type.value == <<6::16>>
    assert_rd_zero()
  end

  test "out-of-bailiwick glue is ignored next to in-zone glue", %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [a]}} = Recursor.resolve("www.example.test", 1, opts)
    assert a.data.data == {192, 0, 2, 80}
    refute Enum.any?(queries(), fn {ip, _, _, _} -> ip == @evil end)
  end

  # bad.test's only glue is ns.evil. A 127.0.0.66, outside the referral zone, so
  # the NS name must be resolved instead; ns.evil. does not exist, so: servfail.
  test "a referral whose only glue is out of bailiwick never contacts that address",
       %{opts: opts} do
    assert {:error, :servfail} = Recursor.resolve("www.bad.test", 1, opts)
    sent = assert_rd_zero()
    refute Enum.any?(sent, fn {ip, _, _, _} -> ip == @evil end)
    assert {@root, "ns.evil", 1, 0} in sent
  end

  test "glue and delegation NS never reach the client-answer cache keys", %{opts: opts} do
    cache = Cache.new()
    authoritative = rr("ns.example.test", 1, {10, 9, 9, 9})
    Cache.put(cache, "ns.example.test", 1, %{rcode: 0, answers: [authoritative], authority: []})

    opts = Keyword.put(opts, :cache, cache)
    assert {:ok, %{answers: [_]}} = Recursor.resolve("www.example.test", 1, opts)
    assert_rd_zero()

    assert {:ok, %{answers: [kept]}} = Cache.get(cache, "ns.example.test", 1)
    assert kept.data.data == {10, 9, 9, 9}
    assert :miss = Cache.get(cache, "ns.test", 1)
    assert :miss = Cache.get(cache, "test", 2)
    assert :miss = Cache.get(cache, "example.test", 2)
  end

  test "a glueless NS name is resolved first, then resolution continues", %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [a]}} = Recursor.resolve("www.noglue.test", 1, opts)
    assert a.data.data == {192, 0, 2, 81}

    assert Enum.map(queries(), fn {ip, name, type, _} -> {ip, name, type} end) == [
             {@root, "www.noglue.test", 1},
             {@tld, "www.noglue.test", 1},
             {@root, "ns.other.test", 1},
             {@tld, "ns.other.test", 1},
             {@leaf, "www.noglue.test", 1}
           ]
  end

  test "glue outside the child zone but inside the referring server's zone is used",
       %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [a]}} = Recursor.resolve("www.sib.test", 1, opts)
    assert a.data.data == {192, 0, 2, 82}

    # ns.example.test is not under sib.test but is under test., the zone of the
    # server that sent the referral; the glueless ns.other.test is never resolved.
    assert Enum.map(queries(), fn {ip, name, _, _} -> {ip, name} end) == [
             {@root, "www.sib.test"},
             {@tld, "www.sib.test"},
             {@leaf, "www.sib.test"}
           ]
  end

  test "every glued nameserver is kept and a dead first server fails over", %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [a]}} = Recursor.resolve("www.multi.test", 1, opts)
    assert a.data.data == {192, 0, 2, 82}

    assert Enum.map(queries(), fn {ip, _, _, _} -> ip end) == [@root, @tld, @dead, @leaf]
  end

  test "glueless nameservers are resolved only after every glued server failed",
       %{opts: opts} do
    assert {:ok, %{rcode: 0, answers: [a]}} = Recursor.resolve("www.mixed.test", 1, opts)
    assert a.data.data == {192, 0, 2, 82}

    assert Enum.map(queries(), fn {ip, name, _, _} -> {ip, name} end) == [
             {@root, "www.mixed.test"},
             {@tld, "www.mixed.test"},
             {@dead, "www.mixed.test"},
             {@root, "ns.other.test"},
             {@tld, "ns.other.test"},
             {@leaf, "www.mixed.test"}
           ]
  end

  test "a CNAME in a cached delegation NS set is not used as a nameserver", %{opts: opts} do
    cache = Cache.new()
    infra = 0x10000

    Cache.put(cache, "example.test", infra + 2, %{
      rcode: 0,
      answers: [rr("example.test", 5, "ns.evil.")],
      authority: []
    })

    Cache.put(cache, "ns.evil", infra + 1, %{
      rcode: 0,
      answers: [rr("ns.evil", 1, @evil)],
      authority: []
    })

    opts = Keyword.put(opts, :cache, cache)
    assert {:ok, %{answers: [a]}} = Recursor.resolve("www.example.test", 1, opts)
    assert a.data.data == {192, 0, 2, 80}
    assert Enum.map(queries(), fn {ip, _, _, _} -> ip end) == [@root, @tld, @leaf]
  end

  test "records outside the query name and CNAME chain are dropped", %{opts: opts} do
    assert {:ok, %{answers: answers}} = Recursor.resolve("www.example.test", 1, opts)
    assert Enum.map(answers, &to_string(&1.name)) == ["www.example.test."]
    assert_rd_zero()
  end

  test "a CNAME loop is a servfail and finishes quickly", %{opts: opts} do
    {micros, result} = :timer.tc(fn -> Recursor.resolve("a.loop.test", 1, opts) end)
    assert result == {:error, :servfail}
    assert micros < 1_000_000
    assert_rd_zero()
  end

  test "retains the cause before returning SERVFAIL", %{opts: opts} do
    enable_dns_log()

    for {limits, reason} <- [
          {[deadline_ms: 0], :deadline},
          {[max_steps: 1], :step_limit},
          {[max_cname: 0], :cname_limit},
          {[], :loop}
        ] do
      trace = trace()

      assert {:error, :servfail} =
               Recursor.resolve("a.loop.test", 1, [trace: trace] ++ limits ++ opts)

      assert [%{category: :recursive, reason: ^reason, attempt: count}] =
               await_dns_events(
                 &(&1[:request_id] == trace.request_id and &1.event == :failure),
                 1
               )

      assert count == length(queries())
    end
  end

  test "mutual glueless referrals are a servfail within max_steps", %{opts: opts} do
    opts = Keyword.put(opts, :max_steps, 20)
    {micros, result} = :timer.tc(fn -> Recursor.resolve("www.ping.test", 1, opts) end)
    assert result == {:error, :servfail}
    assert micros < 1_000_000
    assert length(assert_rd_zero()) <= 20
  end

  test "an exhausted deadline is a servfail" do
    {:ok, silent} = FakeDnsServer.start_link(@root, 0, recorder(self(), @root, fn _ -> :drop end))
    opts = [root_hints: [{@root, FakeDnsServer.port(silent)}], deadline_ms: 300]
    {micros, result} = :timer.tc(fn -> Recursor.resolve("www.example.test", 1, opts) end)
    assert result == {:error, :servfail}
    assert micros < 1_000_000
    assert_rd_zero()
  end

  test "TXT, MX, HTTPS and type 65280 answers come back unchanged", %{opts: opts} do
    for type <- [16, 15, 65, 65_280] do
      assert {:ok, %{rcode: 0, answers: [record]}} =
               Recursor.resolve("t.example.test", type, opts)

      expected = typed_record(type)
      assert record.type.value == <<type::16>>
      assert to_string(record.name) == "t.example.test."
      assert record.ttl == expected.ttl
      assert DNS.to_iodata(record.data) == DNS.to_iodata(expected.data)
    end

    assert_rd_zero()
  end

  test "referral NS and glue are cached and reused", %{opts: opts} do
    cache = Cache.new()
    opts = Keyword.put(opts, :cache, cache)
    assert {:ok, _} = Recursor.resolve("www.example.test", 1, opts)
    queries()
    assert {:ok, %{answers: [_, _]}} = Recursor.resolve("alias.example.test", 1, opts)
    assert Enum.map(queries(), fn {ip, _, _, _} -> ip end) == [@leaf]
  end

  test "root hints list the 13 IANA root servers" do
    servers = RootHints.servers()
    assert length(servers) == 13
    assert {"a.root-servers.net", {198, 41, 0, 4}, _} = hd(servers)
    assert Enum.all?(servers, fn {_, {_, _, _, _}, {_, _, _, _, _, _, _, _}} -> true end)
  end

  test "non-authoritative answers and negatives fail over to another nameserver" do
    for {rcode, answers, authority} <- [
          {0, [www()], []},
          {0, [rr("www.example.test", 5, "other.example.test.")], []},
          {3, [], [soa("example.test")]},
          {0, [], [soa("example.test")]}
        ] do
      bad =
        single_server(fn q ->
          message = Message.from_iodata(reply(q, rcode, answers, authority))
          DNS.to_iodata(%{message | header: %{message.header | aa: 0}})
        end)

      good = single_server(fn q -> reply(q, 0, [www()]) end)

      assert {:ok, %{rcode: 0, answers: [answer]}} =
               Recursor.resolve("www.example.test", 1, root_hints: [bad, good])

      assert answer.data.data == {192, 0, 2, 80}
    end
  end

  test "a contradictory NXDOMAIN with positive data and a wrong-class answer are lame" do
    for answers <- [[www()], [%{www() | class: DNS.Class.new(3)}]] do
      rcode = if hd(answers).class.value == <<1::16>>, do: 3, else: 0
      bad = single_server(fn q -> reply(q, rcode, answers) end)
      good = single_server(fn q -> reply(q, 0, [www()]) end)
      owner = self()

      checked =
        single_server(fn q ->
          send(owner, :valid_server)
          reply(q, 0, [www()])
        end)

      assert {:ok, %{rcode: 0, answers: [_]}} =
               Recursor.resolve("www.example.test", 1, root_hints: [bad, checked, good])

      assert_receive :valid_server
    end
  end

  test "a CNAME and authoritative terminal negative are returned without a redundant lookup" do
    owner = self()
    cname = rr("alias.example.test", 5, "missing.example.test.")
    soa = soa("example.test")
    {m, r, s, refresh, retry, expire, _} = soa.data.data
    soa = Record.new("example.test", 6, 1, 300, {m, r, s, refresh, retry, expire, 5})

    for rcode <- [0, 3] do
      server =
        single_server(fn q ->
          send(owner, :negative_query)
          reply(q, rcode, [cname], [soa])
        end)

      assert {:ok, %{rcode: ^rcode, answers: [^cname], authority: [negative]}} =
               Recursor.resolve("alias.example.test", 1, root_hints: [server])

      assert negative.ttl == 5
      assert negative.data == soa.data
      assert_receive :negative_query
      refute_received :negative_query
    end
  end

  test "a cyclic glueless nameserver cannot starve a working sibling", %{opts: opts} do
    assert {:ok, %{answers: [answer]}} =
             Recursor.resolve("www.cyclic.test", 1, Keyword.put(opts, :max_steps, 20))

    assert answer.data.data == {192, 0, 2, 82}
    assert length(assert_rd_zero()) < 20
  end

  test "a failed cached delegation is refreshed from the roots", %{opts: opts} do
    enable_dns_log()
    trace = trace()
    cache = Cache.new()

    Cache.put(cache, "example.test", 0x10000 + 2, %{
      rcode: 0,
      answers: [rr("example.test", 2, "old.example.test.")],
      authority: []
    })

    Cache.put(cache, "old.example.test", 0x10000 + 1, %{
      rcode: 0,
      answers: [rr("old.example.test", 1, @tld)],
      authority: []
    })

    assert {:ok, %{answers: [answer]}} =
             Recursor.resolve("www.example.test", 1, [trace: trace, cache: cache] ++ opts)

    assert answer.data.data == {192, 0, 2, 80}
    assert Enum.map(queries(), fn {ip, _, _, _} -> ip end) == [@tld, @root, @tld, @leaf]

    assert [
             %{event: :delegation_cache_hit},
             %{event: :root_fallback, reason: :delegation_failed},
             %{event: :referral},
             %{event: :referral}
           ] =
             await_dns_events(
               &(&1[:request_id] == trace.request_id and
                   &1.event in [
                     :delegation_cache_hit,
                     :root_fallback,
                     :referral,
                     :answer_cache_hit
                   ]),
               4
             )
  end

  test "a warm delegation preserves both cached address families", %{opts: opts} do
    ip = {0, 0, 0, 0, 0, 0, 0, 1}

    {:ok, server} =
      FakeDnsServer.start_link(ip, Keyword.fetch!(opts, :port), fn q ->
        reply(q, 0, [rr("www.v6.test", 1, {192, 0, 2, 90})])
      end)

    cache = Cache.new()

    Cache.put(cache, "v6.test", 0x10000 + 2, %{
      rcode: 0,
      answers: [rr("v6.test", 2, "ns.v6.test.")],
      authority: []
    })

    for {type, address} <- [{1, @tld}, {28, ip}] do
      Cache.put(cache, "ns.v6.test", 0x10000 + type, %{
        rcode: 0,
        answers: [rr("ns.v6.test", type, address)],
        authority: []
      })
    end

    assert {:ok, %{answers: [%{data: %{data: {192, 0, 2, 90}}}]}} =
             Recursor.resolve("www.v6.test", 1,
               cache: cache,
               ipv6: true,
               root_hints: [],
               port: FakeDnsServer.port(server)
             )
  end

  ## fake servers

  defp single_server(handler) do
    {:ok, pid} = FakeDnsServer.start_link({127, 0, 0, 1}, 0, handler)
    {{127, 0, 0, 1}, FakeDnsServer.port(pid)}
  end

  defp recorder(test, ip, handler) do
    fn q ->
      [question] = q.qdlist
      name = question.name |> to_string() |> String.trim_trailing(".") |> String.downcase()
      <<type::16>> = question.type.value
      send(test, {:query, ip, name, type, q.header.rd})
      handler.({q, name, type})
    end
  end

  defp root({q, _name, _type}) do
    referral(q, "test", [{"ns.test", {127, 0, 0, 11}}])
  end

  defp tld({q, name, type}) do
    cond do
      under?(name, "example.test") ->
        referral(q, "example.test", [
          {"ns.evil", {127, 0, 0, 66}},
          {"ns.example.test", {127, 0, 0, 12}}
        ])

      under?(name, "bad.test") ->
        referral(q, "bad.test", [{"ns.evil", {127, 0, 0, 66}}])

      under?(name, "noglue.test") ->
        referral(q, "noglue.test", [{"ns.other.test", nil}])

      under?(name, "sib.test") ->
        referral(q, "sib.test", [{"ns.example.test", {127, 0, 0, 12}}, {"ns.other.test", nil}])

      under?(name, "multi.test") ->
        # Dead servers on both sides of the live one, so whichever end the
        # glue list is read from, a dead server is tried first.
        referral(q, "multi.test", [
          {"ns1.multi.test", {127, 0, 0, 13}},
          {"ns2.multi.test", {127, 0, 0, 12}},
          {"ns3.multi.test", {127, 0, 0, 13}}
        ])

      under?(name, "mixed.test") ->
        referral(q, "mixed.test", [{"ns.dead.test", {127, 0, 0, 13}}, {"ns.other.test", nil}])

      under?(name, "cyclic.test") ->
        referral(q, "cyclic.test", [{"ns.cyclic.test", nil}, {"ns.other.test", nil}])

      under?(name, "ping.test") ->
        referral(q, "ping.test", [{"ns.pong.test", nil}])

      under?(name, "pong.test") ->
        referral(q, "pong.test", [{"ns.ping.test", nil}])

      name == "ns.other.test" and type == 1 ->
        reply(q, 0, [rr("ns.other.test", 1, {127, 0, 0, 12})])

      name == "a.loop.test" ->
        reply(q, 0, [rr("a.loop.test", 5, "b.loop.test.")])

      name == "b.loop.test" ->
        reply(q, 0, [rr("b.loop.test", 5, "a.loop.test.")])

      true ->
        reply(q, 3, [], [soa("test")])
    end
  end

  defp leaf({q, name, type}) do
    case {name, type} do
      {"www.example.test", 1} ->
        reply(q, 0, [rr("junk.example.test", 1, {192, 0, 2, 99}), www()])

      {"www.example.test", _} ->
        reply(q, 0, [], [soa("example.test")])

      {"alias.example.test", 1} ->
        reply(q, 0, [rr("alias.example.test", 5, "www.example.test."), www()])

      {"chain.example.test", 1} ->
        # Target is out of this server's zone: the A here must not be trusted.
        reply(q, 0, [
          rr("chain.example.test", 5, "www.noglue.test."),
          rr("www.noglue.test", 1, {6, 6, 6, 6})
        ])

      {"t.example.test", type} when type in [16, 15, 65, 65_280] ->
        reply(q, 0, [typed_record(type)])

      {"www.noglue.test", 1} ->
        reply(q, 0, [rr("www.noglue.test", 1, {192, 0, 2, 81})])

      {name, 1}
      when name in ["www.sib.test", "www.multi.test", "www.mixed.test", "www.cyclic.test"] ->
        reply(q, 0, [rr(name, 1, {192, 0, 2, 82})])

      _ ->
        reply(q, 3, [], [soa("example.test")])
    end
  end

  defp evil({q, name, _type}), do: reply(q, 0, [rr(name, 1, {6, 6, 6, 6})])

  defp www, do: rr("www.example.test", 1, {192, 0, 2, 80})

  defp typed_record(16), do: rr("t.example.test", 16, ["v=spf1", "hello world"])
  defp typed_record(15), do: rr("t.example.test", 15, {10, "mx.example.test."})
  defp typed_record(65), do: rr("t.example.test", 65, @https)
  defp typed_record(65_280), do: rr("t.example.test", 65_280, <<1, 2, 3, 4, 5>>)

  defp under?(name, zone), do: name == zone or String.ends_with?(name, "." <> zone)

  defp referral(q, zone, servers) do
    ns = Enum.map(servers, fn {host, _} -> rr(zone, 2, host <> ".") end)
    glue = for {host, ip} <- servers, ip != nil, do: rr(host, 1, ip)
    reply(q, 0, [], ns, glue)
  end

  defp soa(zone) do
    rr(
      zone,
      6,
      {Domain.new("ns." <> zone), Domain.new("hostmaster." <> zone), 1, 3600, 600, 86_400, 300}
    )
  end

  defp rr(name, type, data), do: Record.new(name, type, 1, 300, data)

  defp reply(q, rcode, answers, authority \\ [], additional \\ []) do
    header = %{
      q.header
      | qr: 1,
        aa: if(authority == [] or additional == [], do: 1, else: 0),
        rcode: DNS.Message.RCode.new(rcode),
        ancount: length(answers),
        nscount: length(authority),
        arcount: length(additional)
    }

    DNS.to_iodata(%Message{
      header: header,
      qdlist: q.qdlist,
      anlist: answers,
      nslist: authority,
      arlist: additional
    })
  end

  ## assertions

  defp trace, do: Log.start(%{log_metadata: %{service_id: "recursive"}}, :udp, @root, [])

  # Drains the recorded upstream queries; every one must have been sent with RD=0.
  defp queries do
    sent = drain([])
    assert Enum.all?(sent, fn {_, _, _, rd} -> rd == 0 end)
    sent
  end

  defp drain(acc) do
    receive do
      {:query, ip, name, type, rd} -> drain([{ip, name, type, rd} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_rd_zero do
    sent = queries()
    assert sent != []
    sent
  end
end
