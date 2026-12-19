defmodule YellowDog.Worker.DnsAdapterTest do
  use ExUnit.Case, async: false

  import YellowDog.Worker.Test.DnsLogHelpers
  alias DNS.Message
  alias DNS.Message.{EDNS0, Question, Record}
  alias YellowDog.ConfigSpec
  alias YellowDog.Worker.Dns.ProtocolAdapter
  alias YellowDog.Worker.DnsAdapter
  alias YellowDog.Worker.EventLog
  alias YellowDog.Worker.Test.FakeDnsServer

  test "accepted idle and partial clients cannot block another TCP client or UDP" do
    {adapter, port} = adapter()
    idle = connect(port)
    accepted_owner(idle)
    partial = connect(port)
    :ok = :gen_tcp.send(partial, <<40::16, 1, 2>>)

    assert {:ok, _} = query(:udp, port, "ns1.example.com.", 1)
    valid = connect(port)
    send_query(valid, "ns1.example.com.", 1)
    assert {:ok, response} = receive_response(valid, 500)
    assert [%{data: %{data: {192, 0, 2, 53}}}] = response.anlist
    assert DnsAdapter.status(adapter).ready
  end

  test "a TCP session handles sequential and pipelined framed requests" do
    {_adapter, port} = adapter()
    client = connect(port)

    for type <- [1, 6, 2] do
      send_query(client, "example.com.", type)
      assert {:ok, response} = receive_response(client)
      assert [%{type: %{value: <<^type::16>>}}] = response.qdlist
    end

    send_query(client, "ns1.example.com.", 1)
    send_query(client, "example.com.", 6)
    assert {:ok, %{anlist: [%{type: %{value: <<1::16>>}}]}} = receive_response(client)
    assert {:ok, %{anlist: [%{type: %{value: <<6::16>>}}]}} = receive_response(client)
  end

  test "malformed and oversized frames close only their own session" do
    {adapter, port} = adapter()
    original = :sys.get_state(adapter)

    for frame <- [<<11::16>>, <<4097::16>>, <<12::16, 0::96>>] do
      bad = connect(port)
      :ok = :gen_tcp.send(bad, frame)
      assert {:error, :closed} = :gen_tcp.recv(bad, 0, 3000)
      assert {:ok, _} = query(:tcp, port, "ns1.example.com.", 1)
      assert {:ok, _} = query(:udp, port, "ns1.example.com.", 1)
      assert :sys.get_state(adapter).acceptor == original.acceptor
      assert :sys.get_state(adapter).udp == original.udp
    end
  end

  test "malformed UDP datagrams leave the endpoint available for subsequent queries" do
    {adapter, port} = adapter()
    original = :sys.get_state(adapter).udp

    assert {:error, :timeout} = query_wire(:udp, port, <<0::96>>, 100)

    assert {:ok, %{anlist: [%{data: %{data: {192, 0, 2, 53}}}]}} =
             query(:udp, port, "ns1.example.com.", 1)

    assert DnsAdapter.status(adapter).ready
    assert :sys.get_state(adapter).udp == original
  end

  test "a failed TCP handler does not restart listeners or interrupt another session" do
    {adapter, port} = adapter()
    bad = connect(port)
    handler = accepted_owner(bad)
    good = connect(port)
    original = :sys.get_state(adapter)
    monitor = Process.monitor(handler)
    Process.exit(handler, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^handler, :killed}
    assert {:error, :closed} = :gen_tcp.recv(bad, 0, 1000)
    send_query(good, "ns1.example.com.", 1)
    assert {:ok, _} = receive_response(good)
    assert {:ok, _} = query(:udp, port, "ns1.example.com.", 1)
    assert :sys.get_state(adapter).acceptor == original.acceptor
    assert :sys.get_state(adapter).udp == original.udp
  end

  test "TCP idle and incomplete body deadlines close their sessions" do
    {_adapter, port} = adapter()
    idle = connect(port)
    accepted_owner(idle)
    assert {:error, :closed} = :gen_tcp.recv(idle, 0, 3000)
    partial = connect(port)
    :ok = :gen_tcp.send(partial, <<40::16, 1, 2>>)
    assert {:error, :closed} = :gen_tcp.recv(partial, 0, 3000)
    assert {:ok, _} = query(:tcp, port, "ns1.example.com.", 1)
  end

  test "a fragmented valid frame is completed independently of another client" do
    {_adapter, port} = adapter()
    client = connect(port)
    wire = packet("ns1.example.com.", 1)
    <<first, rest::binary>> = <<byte_size(wire)::16, wire::binary>>
    :ok = :gen_tcp.send(client, <<first>>)
    accepted_owner(client)
    assert {:ok, _} = query(:tcp, port, "example.com.", 6)
    :ok = :gen_tcp.send(client, rest)
    assert {:ok, %{anlist: [%{data: %{data: {192, 0, 2, 53}}}]}} = receive_response(client)
  end

  test "a client that stops reading cannot retain a handler past the send deadline" do
    zone =
      update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
        [soa, ns, address] = records
        [soa, ns | for(_index <- 1..1800, do: address)]
      end)

    {adapter, port} = adapter([zone])

    {:ok, client} =
      :gen_tcp.connect(
        {127, 0, 0, 1},
        port,
        [:binary, active: false, recbuf: 1024, buffer: 2048],
        1000
      )

    on_exit(fn -> :gen_tcp.close(client) end)
    handler = accepted_owner(client)
    monitor = Process.monitor(handler)
    wire = packet("ns1.example.com.", 1)
    frame = <<byte_size(wire)::16, wire::binary>>
    :ok = :gen_tcp.send(client, :binary.copy(frame, 256))
    assert queued_send?(handler, System.monotonic_time(:millisecond) + 2000)
    assert {:ok, _} = query(:tcp, port, "example.com.", 6)
    assert {:ok, _} = query(:udp, port, "example.com.", 6)
    assert_receive {:DOWN, ^monitor, :process, ^handler, _}, 3000
    assert DnsAdapter.status(adapter).ready
  end

  test "TCP connection capacity is bounded and becomes reusable after a client exits" do
    {adapter, port} = adapter()
    state = :sys.get_state(adapter)
    assert is_pid(Map.get(state, :sessions))

    clients =
      for _index <- 1..32 do
        client = connect(port)
        accepted_owner(client)
        client
      end

    assert length(Task.Supervisor.children(state.sessions)) == 32
    excess = connect(port)
    assert {:error, :closed} = :gen_tcp.recv(excess, 0, 500)
    [first | _rest] = clients
    handler = accepted_owner(first)
    monitor = Process.monitor(handler)
    :gen_tcp.close(first)
    assert_receive {:DOWN, ^monitor, :process, ^handler, _}, 1000
    assert {:ok, _} = query(:tcp, port, "ns1.example.com.", 1)
  end

  test "stop observes active TCP handlers and listeners terminating" do
    {adapter, port} = adapter()
    clients = for _index <- 1..3, do: connect(port)
    handlers = Enum.map(clients, &accepted_owner/1)
    monitors = Enum.map(handlers, &{&1, Process.monitor(&1)})
    assert :ok = GenServer.stop(adapter)

    for {handler, monitor} <- monitors do
      assert_receive {:DOWN, ^monitor, :process, ^handler, _}, 1000
    end

    for client <- clients, do: assert({:error, :closed} == :gen_tcp.recv(client, 0, 500))
    assert_listeners_closed(port)
  end

  test "negative SOA TTL is capped without changing positive TTL or any SOA RDATA" do
    for {ttl, minimum} <- [{3600, 60}, {60, 3600}, {3600, 0}], transport <- [:udp, :tcp] do
      zone =
        resource("192.0.2.53")
        |> put_in(["content", "records", Access.at(0), "ttl"], ttl)
        |> put_in(["content", "records", Access.at(0), "data", "minimum"], minimum)
        |> update_in(["content", "records"], fn records ->
          records ++
            [
              %{
                "name" => "leaf.branch.example.com.",
                "type" => "A",
                "ttl" => 300,
                "data" => %{"address" => "192.0.2.1"}
              }
            ]
        end)

      {adapter, port} = adapter([zone])
      assert {:ok, %{anlist: [positive]}} = query(transport, port, "example.com.", 6)
      assert positive.ttl == ttl

      for {name, type, rcode} <- [
            {"absent.example.com.", 1, 3},
            {"ns1.example.com.", 2, 0},
            {"branch.example.com.", 1, 0}
          ] do
        assert {:ok, negative} = query(transport, port, name, type)
        assert negative.header.rcode.value == <<rcode::4>>
        assert negative.header.aa == 1
        assert negative.anlist == []
        assert [authority] = negative.nslist
        assert authority == %{positive | ttl: min(ttl, minimum)}
      end

      assert {:ok, %{anlist: [^positive]}} = query(transport, port, "example.com.", 6)
      assert :ok = GenServer.stop(adapter)
      assert_listeners_closed(port)
    end
  end

  test "serves authoritative SOA, NS, A and negative replies over UDP and TCP; swaps content" do
    port = free_port()
    service = service(port)
    resource = resource("192.0.2.53")

    adapter =
      start_supervised!({DnsAdapter, service: service, resources: [resource]},
        restart: :temporary
      )

    assert DnsAdapter.status(adapter).ready

    assert DnsAdapter.status(adapter).loaded_resources == [
             %{"id" => "zone-example", "version" => 1, "digest" => "one"}
           ]

    for transport <- [:udp, :tcp] do
      assert {:ok, a} = query(transport, port, "ns1.example.com.", 1)
      assert a.header.aa == 1
      assert a.header.rcode.value == <<0::4>>
      assert Enum.map(a.anlist, & &1.data.data) == [{192, 0, 2, 53}]

      assert {:ok, ns} = query(transport, port, "example.com.", 2)
      assert length(ns.anlist) == 1
      assert to_string(hd(ns.anlist).data.data) == "ns1.example.com."

      assert {:ok, soa} = query(transport, port, "example.com.", 6)
      assert length(soa.anlist) == 1

      assert {:ok, nxdomain} = query(transport, port, "absent.example.com.", 1)
      assert nxdomain.header.aa == 1
      assert nxdomain.header.rcode.value == <<3::4>>
      assert length(nxdomain.nslist) == 1

      assert {:ok, nodata} = query(transport, port, "ns1.example.com.", 2)
      assert nodata.header.rcode.value == <<0::4>>
      assert nodata.anlist == []
      assert length(nodata.nslist) == 1
    end

    assert :ok = DnsAdapter.update(adapter, service, [resource("192.0.2.54", 2)])
    assert {:ok, changed} = query(:udp, port, "ns1.example.com.", 1)
    assert Enum.map(changed.anlist, & &1.data.data) == [{192, 0, 2, 54}]

    assert {:error, :listener_change_requires_restart} =
             DnsAdapter.update(adapter, service(port + 1), [resource])

    assert {:ok, unchanged} = query(:tcp, port, "ns1.example.com.", 1)
    assert Enum.map(unchanged.anlist, & &1.data.data) == [{192, 0, 2, 54}]

    assert :ok = stop_supervised(DnsAdapter)
    assert_listeners_closed(port)
  end

  test "serves authoritative AAAA, CNAME, MX, TXT and PTR records" do
    port = free_port()

    fixtures = [
      {"*.example.com.", "AAAA", %{"address" => "2001:db8::42"}},
      {"alias.example.com.", "CNAME", %{"target" => "ns1.example.com."}},
      {"example.com.", "MX", %{"preference" => 10, "exchange" => "mail.example.com."}},
      {"_policy.branch.example.com.", "TXT", %{"strings" => ["", "first", "second"]}},
      {"reverse.example.com.", "PTR", %{"target" => "ptr.example.com."}}
    ]

    records =
      Enum.map(fixtures, fn {name, type, data} ->
        %{"name" => name, "type" => type, "ttl" => 120, "data" => data}
      end)

    resource = update_in(resource("192.0.2.53"), ["content", "records"], &(&1 ++ records))

    start_supervised!({DnsAdapter, service: service(port), resources: [resource]},
      restart: :temporary
    )

    for transport <- [:udp, :tcp] do
      assert {:ok, aaaa} = query(transport, port, "missing.example.com.", 28)
      assert aaaa.header.aa == 1

      assert [%{ttl: 120, name: name, data: %{data: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 0x42}}}] =
               aaaa.anlist

      assert to_string(name) == "missing.example.com."

      assert {:ok, cname} = query(transport, port, "alias.example.com.", 5)
      assert [%{data: %{data: target}}] = cname.anlist
      assert to_string(target) == "ns1.example.com."

      assert {:ok, chain} = query(transport, port, "alias.example.com.", 1)
      assert [%{type: %{value: <<5::16>>}}, %{data: %{data: {192, 0, 2, 53}}}] = chain.anlist

      assert {:ok, mx} = query(transport, port, "example.com.", 15)
      assert [%{data: %{data: {10, exchange}}}] = mx.anlist
      assert to_string(exchange) == "mail.example.com."

      assert {:ok, txt} = query(transport, port, "_policy.branch.example.com.", 16)
      assert [%{data: %{data: ["", "first", "second"]}}] = txt.anlist

      assert {:ok, ptr} = query(transport, port, "reverse.example.com.", 12)
      assert [%{data: %{data: target}}] = ptr.anlist
      assert to_string(target) == "ptr.example.com."

      assert {:ok, nonterminal} = query(transport, port, "branch.example.com.", 28)
      assert nonterminal.header.rcode.value == <<0::4>>
      assert nonterminal.anlist == []

      assert {:ok, blocked} = query(transport, port, "missing.branch.example.com.", 28)
      assert blocked.header.rcode.value == <<3::4>>
      assert blocked.anlist == []
    end
  end

  test "serves cloud SRV, CAA, HTTPS and SVCB data without changing its wire values" do
    params = ~s(alpn="h3,h2" port=8443 ipv4hint=192.0.2.10)

    wire_params =
      <<1::16, 6::16, 2, "h3", 2, "h2", 3::16, 2::16, 8443::16, 4::16, 4::16, 192, 0, 2, 10>>

    fixtures = [
      config_record("_sip._tcp.example.com.", "SRV", %{
        "priority" => 10,
        "weight" => 20,
        "port" => 5060,
        "target" => "sip.example.com."
      }),
      config_record("_void._tcp.example.com.", "SRV", %{
        "priority" => 0,
        "weight" => 0,
        "port" => 0,
        "target" => "."
      }),
      config_record("example.com.", "CAA", %{
        "flags" => 128,
        "tag" => "issue",
        "value" => "letsencrypt.org"
      }),
      config_record("example.com.", "HTTPS", %{
        "priority" => 1,
        "target" => ".",
        "params" => params
      }),
      config_record("_service.example.com.", "SVCB", %{
        "priority" => 0,
        "target" => "service.example.com.",
        "params" => ""
      })
    ]

    zone = update_in(resource("192.0.2.53"), ["content", "records"], &(&1 ++ fixtures))
    {_adapter, port} = adapter([zone])

    for transport <- [:udp, :tcp] do
      assert {:ok, %{header: %{aa: 1}, anlist: [%{data: %{data: {10, 20, 5060, target}}}]}} =
               query(transport, port, "_sip._tcp.example.com.", 33)

      assert to_string(target) == "sip.example.com."

      assert {:ok, %{anlist: [%{data: %{data: {0, 0, 0, unavailable}}}]}} =
               query(transport, port, "_void._tcp.example.com.", 33)

      assert to_string(unavailable) == "."

      assert {:ok,
              %{header: %{aa: 1}, anlist: [%{data: %{data: {128, "issue", "letsencrypt.org"}}}]}} =
               query(transport, port, "example.com.", 257)

      assert {:ok, %{header: %{aa: 1}, anlist: [%{data: %{data: {1, root, ^wire_params}}}]}} =
               query(transport, port, "example.com.", 65)

      assert to_string(root) == "."

      assert {:ok, %{header: %{aa: 1}, anlist: [%{data: %{data: {0, alias_target, ""}}}]}} =
               query(transport, port, "_service.example.com.", 64)

      assert to_string(alias_target) == "service.example.com."
    end
  end

  test "EDNS negotiates version zero and rejects duplicate OPT records" do
    enable_dns_log()
    {_adapter, port} = logged_adapter("edns-log", [resource("192.0.2.53")], %{})
    message = Message.from_iodata(packet("example.com.", 6))
    message = %{message | header: %{message.header | arcount: 1}}
    unsupported = DNS.to_iodata(message) <> DNS.to_iodata(EDNS0.new({1232, 0, 1, 0, 0, []}))

    duplicate =
      DNS.to_iodata(%{message | header: %{message.header | arcount: 2}}) <>
        DNS.to_iodata(EDNS0.new({1232, 0, 0, 0, 0, []})) <>
        DNS.to_iodata(EDNS0.new({1232, 0, 0, 0, 0, []}))

    for transport <- [:udp, :tcp] do
      assert {:ok, wire} = query_wire(transport, port, unsupported)

      assert %{header: %{rcode: %{value: <<0::4>>}, arcount: 1}, anlist: [], arlist: [opt]} =
               Message.from_iodata(wire)

      assert opt.ttl == 16_777_216
      assert opt.type.value == <<41::16>>

      assert {:ok, wire} = query_wire(transport, port, duplicate)

      assert %{header: %{rcode: %{value: <<1::4>>}, arcount: 1}, anlist: [], arlist: [_]} =
               Message.from_iodata(wire)
    end

    assert Enum.map(responses("edns-log", 4), & &1.rcode) == [16, 1, 16, 1]
  end

  test "abrupt adapter death closes both listeners and permits recovery on the same port" do
    port = free_port()
    service = service(port)
    resources = [resource("192.0.2.53")]

    adapter =
      start_supervised!({DnsAdapter, service: service, resources: resources}, restart: :temporary)

    monitor = Process.monitor(adapter)
    state = :sys.get_state(adapter)
    pool = Abyss.Server.listener_pool_pid(state.udp)

    listener_monitors =
      for pid <- [state.udp, state.acceptor | Abyss.ListenerPool.listener_pids(pool)] do
        {pid, Process.monitor(pid)}
      end

    assert {:ok, _} = query(:udp, port, "ns1.example.com.", 1)
    assert {:ok, _} = query(:tcp, port, "ns1.example.com.", 1)
    assert {:error, :eaddrinuse} = exclusive_udp_listener(port)

    Process.exit(adapter, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^adapter, :killed}, 2_000

    for {pid, ref} <- listener_monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    assert_listeners_closed(port)

    assert {:error, _} =
             Abyss.Client.send_recv({127, 0, 0, 1}, port, packet("ns1.example.com.", 1), 200)

    recovered =
      start_supervised!({DnsAdapter, service: service, resources: resources},
        id: :recovered,
        restart: :temporary
      )

    assert DnsAdapter.status(recovered).ready
    assert {:ok, _} = query(:udp, port, "ns1.example.com.", 1)
    assert {:ok, _} = query(:tcp, port, "ns1.example.com.", 1)
    assert :ok = stop_supervised(:recovered)
    assert_listeners_closed(port)
  end

  describe "query policy" do
    test "delegations return the outer zone cut and in-zone glue over UDP and TCP" do
      zone =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            [
              config_record("child.example.com.", "NS", %{"host" => "ns.child.example.com."}),
              config_record("child.example.com.", "NS", %{"host" => "ns.external.test."}),
              config_record("nested.child.example.com.", "NS", %{
                "host" => "ns.nested.child.example.com."
              }),
              config_record("ns.child.example.com.", "A", %{"address" => "192.0.2.54"}),
              config_record("ns.child.example.com.", "AAAA", %{"address" => "2001:db8::54"}),
              config_record("ns.nested.child.example.com.", "A", %{"address" => "192.0.2.55"}),
              config_record("www.child.example.com.", "A", %{"address" => "192.0.2.99"}),
              config_record("alias.example.com.", "CNAME", %{"target" => "www.child.example.com."}),
              config_record("*.example.com.", "A", %{"address" => "192.0.2.80"})
            ]
        end)

      {_adapter, port} = adapter([zone])

      for transport <- [:udp, :tcp],
          name <- [
            "child.example.com.",
            "www.child.example.com.",
            "nested.child.example.com.",
            "missing.nested.child.example.com."
          ] do
        assert {:ok, wire} = query_wire(transport, port, edns_packet(name, 1, 1232))
        response = Message.from_iodata(wire)
        assert response.header.rcode.value == <<0::4>>
        assert response.header.aa == 0
        assert response.anlist == []

        assert Enum.map(response.nslist, &to_string(&1.name)) ==
                 ["child.example.com.", "child.example.com."]

        assert Enum.map(response.arlist, & &1.type.value) == [<<1::16>>, <<28::16>>, <<41::16>>]

        assert Enum.map(Enum.take(response.arlist, 2), &to_string(&1.name)) ==
                 ["ns.child.example.com.", "ns.child.example.com."]

        assert response.header.arcount == 3
      end

      for transport <- [:udp, :tcp] do
        assert {:ok, %{header: %{aa: 1}, anlist: [%{data: %{data: {192, 0, 2, 80}}}]}} =
                 query(transport, port, "other.example.com.", 1)

        assert {:ok, %{header: %{aa: 1}, anlist: [], nslist: [soa]}} =
                 query(transport, port, "child.example.com.", 43)

        assert soa.type.value == <<6::16>>

        assert {:ok, %{header: %{aa: 1}, anlist: [cname], nslist: ns, arlist: glue}} =
                 query(transport, port, "alias.example.com.", 1)

        assert cname.type.value == <<5::16>>
        assert length(ns) == 2
        assert length(glue) == 2
      end
    end

    test "a loaded child zone answers authoritatively while its DS remains parent-owned" do
      parent =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            [config_record("child.example.com.", "NS", %{"host" => "ns.child.example.com."})]
        end)

      child =
        resource("192.0.2.54")
        |> Jason.encode!()
        |> String.replace("example.com.", "child.example.com.")
        |> Jason.decode!()
        |> Map.put("id", "zone-child")

      {_adapter, port} = adapter([parent, child])

      for transport <- [:udp, :tcp] do
        assert {:ok, %{header: %{aa: 1}, anlist: [%{data: %{data: {192, 0, 2, 54}}}]}} =
                 query(transport, port, "ns1.child.example.com.", 1)

        assert {:ok, %{header: %{aa: 1}, anlist: [], nslist: [soa]}} =
                 query(transport, port, "child.example.com.", 43)

        assert to_string(soa.name) == "example.com."
      end
    end

    test "recursive clients complete a local CNAME through the selected forwarder" do
      test = self()

      upstream =
        fake_upstream(fn q ->
          send(test, {:cname_forward, to_string(hd(q.qdlist).name), q.header.rd})
          upstream_reply(q, [a_record("target.external.test.", 7)])
        end)

      zone =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            [config_record("alias.example.com.", "CNAME", %{"target" => "target.external.test."})]
        end)

      {_adapter, port} =
        adapter([zone], %{
          "recursion" => true,
          "forward_zones" => [forward("external.test.", [upstream])]
        })

      for transport <- [:udp, :tcp] do
        assert {:ok, %{header: %{aa: 1, ra: 1}, anlist: [cname, address]}} =
                 query(transport, port, "alias.example.com.", 1)

        assert cname.type.value == <<5::16>>
        assert address.data.data == {10, 0, 0, 7}

        message = Message.from_iodata(packet("alias.example.com.", 1))
        no_recursion = DNS.to_iodata(%{message | header: %{message.header | rd: 0}})
        assert {:ok, wire} = query_wire(transport, port, no_recursion)

        assert %{header: %{aa: 1}, anlist: [%{type: %{value: <<5::16>>}}]} =
                 Message.from_iodata(wire)
      end

      assert_receive {:cname_forward, "target.external.test.", 1}
      refute_received {:cname_forward, _, _}

      {_adapter, nonrecursive_port} =
        adapter([zone], %{
          "recursion" => false,
          "forward_zones" => [forward("external.test.", [upstream])]
        })

      assert {:ok, %{anlist: [%{type: %{value: <<5::16>>}}]}} =
               query(:udp, nonrecursive_port, "alias.example.com.", 1)

      refute_received {:cname_forward, _, _}
    end

    test "recursive clients complete a local CNAME through iterative resolution" do
      test = self()

      {:ok, root} =
        FakeDnsServer.start_link({127, 0, 0, 10}, 0, fn q ->
          send(test, {:cname_root, to_string(hd(q.qdlist).name), q.header.rd})

          upstream_reply(%{q | header: %{q.header | aa: 1}}, [
            a_record("target.external.test.", 9)
          ])
        end)

      zone =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            [config_record("alias.example.com.", "CNAME", %{"target" => "target.external.test."})]
        end)

      {_adapter, port} =
        adapter([zone], %{"recursion" => true},
          root_hints: [{{127, 0, 0, 10}, FakeDnsServer.port(root)}]
        )

      for transport <- [:udp, :tcp] do
        assert {:ok, %{header: %{aa: 1, ra: 1}, anlist: [cname, address]}} =
                 query(transport, port, "alias.example.com.", 1)

        assert cname.type.value == <<5::16>>
        assert address.data.data == {10, 0, 0, 9}
      end

      assert_receive {:cname_root, "target.external.test.", 0}
      refute_received {:cname_root, _, _}
    end

    test "local CNAME loops return SERVFAIL within the hop limit" do
      zone =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            [
              config_record("one.example.com.", "CNAME", %{"target" => "two.example.com."}),
              config_record("two.example.com.", "CNAME", %{"target" => "one.example.com."})
            ]
        end)

      {_adapter, port} = adapter([zone], %{"recursion" => true})

      for transport <- [:udp, :tcp] do
        assert {:ok, %{header: %{aa: 1, rcode: %{value: <<2::4>>}}, anlist: []}} =
                 query(transport, port, "one.example.com.", 1)
      end
    end

    test "local CNAME completion uses the client's View and its own forwarding cache" do
      test = self()

      upstreams =
        for n <- [7, 8] do
          fake_upstream(fn q ->
            send(test, {:view_cname, n})
            upstream_reply(q, [a_record("target.external.test.", n)])
          end)
        end

      zone =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            [config_record("alias.example.com.", "CNAME", %{"target" => "target.external.test."})]
        end)

      [first, second] = upstreams

      views = [
        view("first", 10, true, [view_network("allow", ["127.0.0.1/32"])]),
        view("second", 20, true, [view_network("allow", ["127.0.0.2/32"])])
      ]

      forwards = [
        forward("external.test.", [first]) |> Map.put("view_id", "first"),
        forward("external.test.", [second]) |> Map.put("view_id", "second")
      ]

      enable_dns_log()

      {_adapter, port} =
        logged_adapter("view-cname-log", [zone], %{"views" => views, "forward_zones" => forwards})

      for transport <- [:udp, :tcp], {source, n} <- [{{127, 0, 0, 1}, 7}, {{127, 0, 0, 2}, 8}] do
        assert {:ok, %{header: %{aa: 1, ra: 1}, anlist: [_, %{data: %{data: {10, 0, 0, ^n}}}]}} =
                 query(transport, port, "alias.example.com.", 1, source)
      end

      assert_receive {:view_cname, 7}
      assert_receive {:view_cname, 8}
      refute_received {:view_cname, _}

      events = responses("view-cname-log", 4)

      assert Enum.map(events, &{&1.view_id, &1.cache}) ==
               [{"first", :miss}, {"second", :miss}, {"first", :hit}, {"second", :hit}]

      assert Enum.all?(events, fn event ->
               event.aa == 1 and event.path == [:authoritative, :forward] and
                 event.authoritative_zone == "example.com." and
                 event.forward_zone == "external.test"
             end)
    end

    test "large referrals truncate UDP without leaving stale additional counts" do
      zone =
        update_in(resource("192.0.2.53"), ["content", "records"], fn records ->
          records ++
            Enum.flat_map(1..15, fn n ->
              host = "nameserver-#{n}.child.example.com."

              [
                config_record("child.example.com.", "NS", %{"host" => host}),
                config_record(host, "A", %{"address" => "192.0.2.#{n}"})
              ]
            end)
        end)

      {_adapter, port} = adapter([zone])

      assert {:ok, %{header: %{tc: 1, ancount: 0, nscount: 0, arcount: 0}, arlist: []}} =
               query(:udp, port, "child.example.com.", 2)

      assert {:ok, full} = query(:tcp, port, "child.example.com.", 2)
      assert full.header.tc == 0
      assert full.header.aa == 0
      assert full.header.nscount == 15
      assert full.header.arcount == 15
      assert length(full.nslist) == 15
      assert length(full.arlist) == 15
    end

    test "an empty allow_query refuses every source with the question echoed" do
      {_adapter, port} = adapter([resource("192.0.2.53")], %{"allow_query" => []})

      for transport <- [:udp, :tcp] do
        assert {:ok, refused} = query(transport, port, "ns1.example.com.", 1)
        assert refused.header.rcode.value == <<5::4>>
        assert refused.header.qr == 1
        assert refused.header.rd == 1
        assert refused.header.ra == 0
        assert refused.header.aa == 0
        assert [%{type: %{value: <<1::16>>}}] = refused.qdlist
        assert refused.anlist == []
      end
    end

    test "a name outside every zone with recursion off is refused" do
      {_adapter, port} = adapter([resource("192.0.2.53")], %{"recursion" => false})
      assert {:ok, refused} = query(:udp, port, "www.elsewhere.test.", 1)
      assert refused.header.rcode.value == <<5::4>>
      assert refused.header.ra == 0
    end

    test "recursion on with unreachable roots answers servfail" do
      {:ok, silent} = FakeDnsServer.start_link({127, 0, 0, 10}, 0, fn _ -> :drop end)
      roots = [root_hints: [{{127, 0, 0, 10}, FakeDnsServer.port(silent)}], deadline_ms: 300]

      {_adapter, port} = adapter([resource("192.0.2.53")], %{"recursion" => true}, roots)
      assert {:ok, failed} = query(:udp, port, "www.elsewhere.test.", 1)
      assert failed.header.rcode.value == <<2::4>>
      assert failed.header.ra == 1
    end

    test "recursion resolves from the root hints and answers with ra=1" do
      test = self()

      {:ok, root} =
        FakeDnsServer.start_link({127, 0, 0, 10}, 0, fn q ->
          send(test, {:recursive_query, :root, q.header.rd})
          ns = Record.new("example.test", 2, 1, 300, "ns.example.test.")
          glue = Record.new("ns.example.test", 1, 1, 300, {127, 0, 0, 12})
          header = %{q.header | qr: 1, ancount: 0, nscount: 1, arcount: 1}
          DNS.to_iodata(%Message{header: header, qdlist: q.qdlist, nslist: [ns], arlist: [glue]})
        end)

      upstream_port = FakeDnsServer.port(root)

      {:ok, _leaf} =
        FakeDnsServer.start_link({127, 0, 0, 12}, upstream_port, fn q ->
          send(test, {:recursive_query, :leaf, q.header.rd})
          upstream_reply(%{q | header: %{q.header | aa: 1}}, [a_record("www.example.test", 9)])
        end)

      {_adapter, port} =
        adapter([resource("192.0.2.53")], %{"recursion" => true},
          root_hints: [{{127, 0, 0, 10}, upstream_port}],
          port: upstream_port
        )

      assert {:ok, answer} = query(:udp, port, "www.example.test.", 1)
      assert answer.header.rcode.value == <<0::4>>
      assert answer.header.ra == 1
      assert answer.header.aa == 0
      assert Enum.map(answer.anlist, & &1.data.data) == [{10, 0, 0, 9}]
      assert_receive {:recursive_query, :root, 0}
      assert_receive {:recursive_query, :leaf, 0}
    end

    test "protocol listeners match client Views and isolate recursive and forwarded caches" do
      test = self()

      {:ok, root} =
        FakeDnsServer.start_link({127, 0, 0, 10}, 0, fn q ->
          name = to_string(hd(q.qdlist).name)
          send(test, {:view_root, name, q.header.rd})

          record =
            if name == "alias.external.test.",
              do: Record.new(name, 5, 1, 60, "x.corp.test."),
              else: a_record(name, 9)

          upstream_reply(%{q | header: %{q.header | aa: 1}}, [record])
        end)

      upstream =
        fake_upstream(fn q ->
          send(test, {:view_forward, q.header.rd})
          upstream_reply(q, [a_record("x.corp.test.", 7)])
        end)

      primary_clients = ["127.0.0.1/32", "127.0.0.2/32"]

      views = [
        view("fallback", nil, true, [view_network("allow", ["127.0.0.3/32"])]),
        view("z-recursive", 10, true, [view_network("allow", primary_clients)]),
        view("a-local", 10, false, [
          view_network("deny", ["127.0.0.2/32"]),
          view_network("allow", primary_clients)
        ])
      ]

      port = free_port()

      config = %{
        "listen" => %{"mode" => "all_ipv4"},
        "transports" => %{"udp" => %{"port" => port}, "tcp" => %{"port" => port}},
        "views" => views,
        "recursion" => true,
        "allow_query" => ["127.0.0.0/8"],
        "forward_zones" => [forward("corp.test.", [upstream])]
      }

      bare_service = service(port) |> Map.put("config", config) |> Map.put("resources", [])

      plan = %{
        "worker_id" => "test-worker",
        "schema_version" => 1,
        "revision" => 1,
        "services" => [bare_service],
        "resources" => []
      }

      assert {:ok, %{"services" => [service]}} = ConfigSpec.normalize_plan(plan)
      resources = [resource("192.0.2.53")]

      adapter =
        start_supervised!(
          {ProtocolAdapter,
           service: service,
           resources: resources,
           data_dir: System.tmp_dir!(),
           recursor_opts: [root_hints: [{{127, 0, 0, 10}, FakeDnsServer.port(root)}]]}
        )

      for transport <- [:udp, :tcp] do
        local_ip = {127, 0, 0, 1}
        recursive_ip = {127, 0, 0, 2}
        fallback_ip = {127, 0, 0, 3}
        denied_ip = {127, 0, 0, 4}

        assert {:ok, %{header: %{ra: 1}, anlist: [%{data: %{data: {10, 0, 0, 9}}}]}} =
                 query(transport, port, "x.external.test.", 1, recursive_ip)

        assert {:ok, %{header: %{ra: 1}, anlist: [%{data: %{data: {10, 0, 0, 9}}}]}} =
                 query(transport, port, "x.external.test.", 1, fallback_ip)

        nonrecursive = Message.from_iodata(packet("x.external.test.", 1))
        nonrecursive = DNS.to_iodata(%{nonrecursive | header: %{nonrecursive.header | rd: 0}})
        assert {:ok, wire} = query_wire(transport, port, nonrecursive, 2_000, recursive_ip)

        assert %{header: %{rcode: %{value: <<5::4>>}, rd: 0, ra: 1}, anlist: []} =
                 Message.from_iodata(wire)

        assert {:ok, %{header: %{rcode: %{value: <<5::4>>}, ra: 0}, anlist: []}} =
                 query(transport, port, "x.external.test.", 1, local_ip)

        assert {:ok, %{header: %{rcode: %{value: <<5::4>>}, ra: 0}}} =
                 query(transport, port, "ns1.example.com.", 1, denied_ip)

        for {ip, ra} <- [{local_ip, 0}, {recursive_ip, 1}] do
          assert {:ok, %{header: %{aa: 1, ra: ^ra}, anlist: [%{data: %{data: {192, 0, 2, 53}}}]}} =
                   query(transport, port, "ns1.example.com.", 1, ip)

          assert {:ok, %{header: %{aa: 0, ra: ^ra}, anlist: [%{data: %{data: {10, 0, 0, 7}}}]}} =
                   query(transport, port, "x.corp.test.", 1, ip)
        end

        # The iterative CNAME chain has its own cache even though the target
        # also has a cached answer obtained directly through a forward zone.
        assert {:ok, %{anlist: [%{type: %{value: <<5::16>>}}, %{data: %{data: {10, 0, 0, 9}}}]}} =
                 query(transport, port, "alias.external.test.", 1, recursive_ip)
      end

      assert_receive {:view_root, "x.external.test.", 0}
      assert_receive {:view_root, "x.external.test.", 0}
      assert_receive {:view_root, "alias.external.test.", 0}
      assert_receive {:view_root, "x.corp.test.", 0}
      assert_receive {:view_forward, 1}
      assert_receive {:view_forward, 1}
      refute_received {:view_root, _, _}
      refute_received {:view_forward, _}

      catch_all_views = [
        view("fallback", nil, false, []),
        view("z-recursive", 10, true, [view_network("allow", primary_clients)]),
        view("a-local", 10, false, [
          view_network("deny", ["127.0.0.2/32", "127.0.0.4/32"]),
          view_network("allow", primary_clients)
        ])
      ]

      assert :ok =
               ProtocolAdapter.update(
                 adapter,
                 put_in(service, ["config", "views"], catch_all_views),
                 resources
               )

      for transport <- [:udp, :tcp] do
        for {source, ra} <- [{{127, 0, 0, 1}, 0}, {{127, 0, 0, 2}, 1}, {{127, 0, 0, 3}, 0}] do
          assert {:ok, %{header: %{aa: 1, ra: ^ra}, anlist: [%{data: %{data: {192, 0, 2, 53}}}]}} =
                   query(transport, port, "ns1.example.com.", 1, source)
        end

        assert {:ok, %{header: %{rcode: %{value: <<5::4>>}, ra: 0}, anlist: []}} =
                 query(transport, port, "ns1.example.com.", 1, {127, 0, 0, 4})
      end

      assert :ok =
               ProtocolAdapter.update(
                 adapter,
                 put_in(service, ["config", "views"], []),
                 resources
               )

      assert {:ok, %{header: %{rcode: %{value: <<5::4>>}, ra: 0}, anlist: []}} =
               query(:tcp, port, "x.external.test.", 1, {127, 0, 0, 2})
    end

    test "each client's View sees only its own authoritative and forwarding zones" do
      local_forwarder =
        fake_upstream(fn q -> upstream_reply(q, [a_record("x.corp.test.", 1)]) end)

      public_forwarder =
        fake_upstream(fn q -> upstream_reply(q, [a_record("x.corp.test.", 3)]) end)

      resources =
        for {view_id, address} <- [{"internal", "192.0.2.1"}, {"fallback", "192.0.2.3"}] do
          resource(address)
          |> Map.merge(%{"id" => "zone-#{view_id}", "view_id" => view_id})
          |> Map.delete("digest")
        end

      port = free_port()

      service = %{
        service(port)
        | "config" => %{
            "listen" => %{"mode" => "all_ipv4"},
            "transports" => %{"udp" => %{"port" => port}, "tcp" => %{"port" => port}},
            "views" => [
              view("internal", 10, false, [view_network("allow", ["127.0.0.1/32"])]),
              view("empty", 20, false, [view_network("allow", ["127.0.0.2/32"])]),
              view("fallback", nil, false, [])
            ],
            "forward_zones" => [
              Map.put(forward("corp.test.", [local_forwarder]), "view_id", "internal"),
              Map.put(forward("corp.test.", [public_forwarder]), "view_id", "fallback")
            ]
          },
          "resources" => Enum.map(resources, & &1["id"])
      }

      plan = %{
        "worker_id" => "test-worker",
        "schema_version" => 1,
        "revision" => 1,
        "services" => [service],
        "resources" => resources
      }

      assert {:ok, %{"services" => [service], "resources" => resources}} =
               ConfigSpec.normalize_plan(plan)

      start_supervised!(
        {ProtocolAdapter, service: service, resources: resources, data_dir: System.tmp_dir!()}
      )

      for transport <- [:udp, :tcp] do
        for client <- [1, 3] do
          source = {127, 0, 0, client}

          assert {:ok, %{header: %{aa: 1}, anlist: [%{data: %{data: {192, 0, 2, ^client}}}]}} =
                   query(transport, port, "ns1.example.com.", 1, source)

          assert {:ok, %{header: %{aa: 0}, anlist: [%{data: %{data: {10, 0, 0, ^client}}}]}} =
                   query(transport, port, "x.corp.test.", 1, source)
        end

        for name <- ["ns1.example.com.", "x.corp.test."] do
          assert {:ok, %{header: %{rcode: %{value: <<5::4>>}}, anlist: []}} =
                   query(transport, port, name, 1, {127, 0, 0, 2})
        end
      end
    end

    test "authoritative zones still answer with aa=1 when recursion and forwarding are on" do
      upstream = fake_upstream(fn _ -> :drop end)

      {_adapter, port} =
        adapter([resource("192.0.2.53")], %{
          "recursion" => true,
          "forward_zones" => [forward(".", [upstream])]
        })

      for transport <- [:udp, :tcp] do
        assert {:ok, a} = query(transport, port, "ns1.example.com.", 1)
        assert a.header.aa == 1
        assert a.header.ra == 0
        assert Enum.map(a.anlist, & &1.data.data) == [{192, 0, 2, 53}]
      end
    end

    test "a forward zone answers from its upstream with ra=1 and caches the answer" do
      enable_dns_log()
      before = EventLog.stats()
      test = self()

      upstream =
        fake_upstream(fn q ->
          send(test, {:upstream_query, to_string(hd(q.qdlist).name), q.header.rd})
          upstream_reply(q, [a_record("a.corp.test", 7)])
        end)

      {adapter, port} =
        logged_adapter("cache-log", [resource("192.0.2.53")], %{
          "forward_zones" => [forward("corp.test.", [upstream])]
        })

      for _ <- 1..2 do
        assert {:ok, answer} = query(:udp, port, "A.Corp.Test.", 1)
        assert answer.header.rcode.value == <<0::4>>
        assert answer.header.ra == 1
        assert answer.header.aa == 0
        assert Enum.map(answer.anlist, & &1.data.data) == [{10, 0, 0, 7}]
      end

      # The next request on an existing connection keeps the warm cache.
      client = connect(port)
      accepted_owner(client)
      {:ok, snapshot} = GenServer.call(adapter, :snapshot)
      assert :ok = YellowDog.Worker.Dns.Log.configure(%{sample_rate: 1.0, details: true}, 60)
      send_query(client, "a.corp.test.", 1)
      assert {:ok, tcp} = receive_response(client)
      assert {:ok, ^snapshot} = GenServer.call(adapter, :snapshot)
      assert Enum.map(tcp.anlist, & &1.data.data) == [{10, 0, 0, 7}]

      assert_receive {:upstream_query, _name, 1}
      refute_receive {:upstream_query, _, _}, 200

      events = await_dns_events(&(&1.service_id == "cache-log" and &1.category != :general), 7)
      assert [q1, attempt, r1, q2, r2, q3, r3] = events
      assert Enum.map([q1, q2, q3], & &1.category) == [:query, :query, :query]
      assert Enum.map([q1, q2, q3], & &1.protocol) == [:udp, :udp, :tcp]
      assert %{category: :forward, event: :attempt, transport: :udp, rcode: 0} = attempt

      assert Enum.map([r1, r2, r3], &{&1.cache, &1.upstream_attempts, &1.send_result}) ==
               [{:miss, 1, :handed_off}, {:hit, 0, :handed_off}, {:hit, 0, :sent}]

      assert q3.qname == :redacted
      assert q3.client_ip == "127.0.0.0/24"
      assert length(Enum.uniq_by(events, & &1.request_id)) == 3

      for group <- [[q1, attempt, r1], [q2, r2], [q3, r3]] do
        assert length(Enum.uniq_by(group, & &1.request_id)) == 1
        assert Enum.map(group, & &1.sequence) == Enum.to_list(1..length(group))
      end

      stats = EventLog.stats()

      for {key, count} <- [{:queries, 3}, {:cache_hits, 2}, {{:upstream_attempts, :forward}, 1}] do
        assert stats[key] == Map.get(before, key, 0) + count
      end
    end

    test "the longest matching forward zone wins" do
      test = self()

      generic =
        fake_upstream(fn q ->
          send(test, :generic)
          upstream_reply(q, [a_record("x.dev.corp.test", 1)])
        end)

      specific =
        fake_upstream(fn q ->
          send(test, :specific)
          upstream_reply(q, [a_record("x.dev.corp.test", 2)])
        end)

      {_adapter, port} =
        adapter([resource("192.0.2.53")], %{
          "forward_zones" => [
            forward("corp.test.", [generic]),
            forward("dev.corp.test.", [specific])
          ]
        })

      assert {:ok, answer} = query(:udp, port, "x.dev.corp.test.", 1)
      assert Enum.map(answer.anlist, & &1.data.data) == [{10, 0, 0, 2}]
      assert_receive :specific
      refute_received :generic
    end

    test "upstream rcode is passed through" do
      upstream =
        fake_upstream(fn q ->
          header = %{q.header | qr: 1, ra: 1, rcode: DNS.Message.RCode.new(3), arcount: 0}
          DNS.to_iodata(%Message{header: header, qdlist: q.qdlist})
        end)

      {_adapter, port} =
        adapter([resource("192.0.2.53")], %{
          "forward_zones" => [forward("corp.test.", [upstream])]
        })

      assert {:ok, nx} = query(:udp, port, "gone.corp.test.", 1)
      assert nx.header.rcode.value == <<3::4>>
      assert nx.header.ra == 1
    end

    test "unreachable forwarders answer servfail" do
      dead = %{"address" => "127.0.0.1", "port" => free_port()}

      {_adapter, port} =
        adapter([resource("192.0.2.53")], %{"forward_zones" => [forward("corp.test.", [dead])]})

      assert {:ok, wire} = query_wire(:udp, port, packet("a.corp.test.", 1), 5_000)
      failed = Message.from_iodata(wire)
      assert failed.header.rcode.value == <<2::4>>
      assert failed.header.ra == 1
    end

    test "large forwarded answers truncate over plain UDP, fit EDNS 1232 and arrive whole over TCP" do
      enable_dns_log()

      upstream =
        fake_upstream(fn q ->
          upstream_reply(q, Enum.map(1..40, &a_record("big.corp.test", &1)))
        end)

      {_adapter, port} =
        logged_adapter("truncation-log", [resource("192.0.2.53")], %{
          "forward_zones" => [forward("corp.test.", [upstream])]
        })

      assert {:ok, wire} = query_wire(:udp, port, packet("big.corp.test.", 1))
      truncated = Message.from_iodata(wire)
      assert byte_size(wire) <= 512
      assert truncated.header.tc == 1
      assert truncated.anlist == []
      assert truncated.arlist == []

      assert {:ok, wire} = query_wire(:udp, port, edns_packet("big.corp.test.", 1, 1232))
      full = Message.from_iodata(wire)
      assert byte_size(wire) <= 1232
      assert full.header.tc == 0
      assert length(full.anlist) == 40
      assert [%{type: %{value: <<41::16>>}}] = full.arlist

      assert {:ok, wire} = query_wire(:udp, port, edns_packet("big.corp.test.", 1, 600))
      clamped_size = byte_size(wire)
      clamped = Message.from_iodata(wire)
      assert byte_size(wire) <= 600
      assert clamped.header.tc == 1
      assert [%{type: %{value: <<41::16>>}}] = clamped.arlist

      assert {:ok, wire} = query_wire(:tcp, port, packet("big.corp.test.", 1))
      tcp = Message.from_iodata(wire)
      assert tcp.header.tc == 0
      assert length(tcp.anlist) == 40

      assert [
               %{tc: 1, ancount: 0, nscount: 0, arcount: 0},
               %{tc: 0, ancount: 40, arcount: 1},
               %{tc: 1, ancount: 0, nscount: 0, arcount: 1, bytes: ^clamped_size},
               %{tc: 0, ancount: 40, arcount: 0, protocol: :tcp}
             ] = responses("truncation-log", 4)
    end

    test "a hung forwarded query does not block an authoritative query" do
      upstream = fake_upstream(fn _ -> :drop end)

      {_adapter, port} =
        adapter([resource("192.0.2.53")], %{
          "forward_zones" => [forward("slow.test.", [upstream])]
        })

      for transport <- [:udp, :tcp] do
        slow = Task.async(fn -> query_wire(transport, port, packet("x.slow.test.", 1), 5_000) end)
        Process.sleep(50)

        {us, result} = :timer.tc(fn -> query(transport, port, "ns1.example.com.", 1) end)
        assert {:ok, %{header: %{aa: 1}}} = result
        assert us < 200_000

        assert {:ok, wire} = Task.await(slow, 6_000)
        assert Message.from_iodata(wire).header.rcode.value == <<2::4>>
      end
    end

    test "update that only changes allow_query takes effect without restarting listeners" do
      {adapter, port} = adapter()
      original = :sys.get_state(adapter)
      assert {:ok, %{header: %{aa: 1}}} = query(:udp, port, "ns1.example.com.", 1)

      denied = service(port, %{"allow_query" => ["10.0.0.0/8"]})
      assert :ok = DnsAdapter.update(adapter, denied, [resource("192.0.2.53")])

      for transport <- [:udp, :tcp] do
        assert {:ok, refused} = query(transport, port, "ns1.example.com.", 1)
        assert refused.header.rcode.value == <<5::4>>
      end

      assert :ok = DnsAdapter.update(adapter, service(port), [resource("192.0.2.53")])
      assert {:ok, %{header: %{aa: 1}}} = query(:tcp, port, "ns1.example.com.", 1)

      state = :sys.get_state(adapter)
      assert state.udp == original.udp
      assert state.acceptor == original.acceptor
      assert state.tcp == original.tcp
    end
  end

  defp assert_listeners_closed(port) do
    assert {:error, :econnrefused} =
             :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 500)

    assert {:ok, socket} = exclusive_udp_listener(port)
    assert :ok = Abyss.Transport.UDP.Unicast.close(socket)
  end

  defp adapter(resources \\ [resource("192.0.2.53")], policy \\ %{}, recursor_opts \\ []) do
    port = free_port()

    adapter =
      start_supervised!(
        {DnsAdapter,
         service: service(port, policy), resources: resources, recursor_opts: recursor_opts},
        id: make_ref(),
        restart: :temporary
      )

    {adapter, port}
  end

  defp responses(service_id, count) do
    await_dns_events(&(&1.service_id == service_id and &1.category == :response), count)
  end

  defp logged_adapter(id, resources, policy) do
    port = free_port()
    service = Map.put(service(port, policy), "id", id)
    pid = start_supervised!({DnsAdapter, service: service, resources: resources}, id: make_ref())
    {pid, port}
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1000)
    on_exit(fn -> :gen_tcp.close(socket) end)
    socket
  end

  defp accepted_owner(client) do
    {:ok, {_, client_port}} = :inet.sockname(client)
    deadline = System.monotonic_time(:millisecond) + 1000
    accepted_owner(client_port, deadline)
  end

  defp accepted_owner(client_port, deadline) do
    owner =
      Enum.find_value(:erlang.ports(), fn socket ->
        with {:ok, {{127, 0, 0, 1}, ^client_port}} <- :inet.peername(socket),
             {:connected, owner} <- :erlang.port_info(socket, :connected),
             {:current_stacktrace, stack} <- Process.info(owner, :current_stacktrace),
             true <-
               Enum.any?(stack, fn {module, function, _, _} ->
                 module == :prim_inet and function in [:recv0, :recv]
               end) do
          owner
        else
          _ -> nil
        end
      end)

    cond do
      is_pid(owner) -> owner
      System.monotonic_time(:millisecond) < deadline -> accepted_owner(client_port, deadline)
      true -> flunk("accepted TCP client did not reach its blocking receive")
    end
  end

  defp queued_send?(handler, deadline) do
    queued =
      Enum.any?(:erlang.ports(), fn socket ->
        :erlang.port_info(socket, :connected) == {:connected, handler} and
          case :erlang.port_info(socket, :queue_size) do
            {:queue_size, size} -> size > 0
            _ -> false
          end
      end)

    cond do
      queued -> true
      System.monotonic_time(:millisecond) < deadline -> queued_send?(handler, deadline)
      true -> false
    end
  end

  defp send_query(client, name, type) do
    wire = packet(name, type)
    :ok = :gen_tcp.send(client, <<byte_size(wire)::16, wire::binary>>)
  end

  defp receive_response(client, timeout \\ 1000) do
    with {:ok, <<size::16>>} <- :gen_tcp.recv(client, 2, timeout),
         {:ok, wire} <- :gen_tcp.recv(client, size, timeout) do
      {:ok, Message.from_iodata(wire)}
    end
  end

  defp exclusive_udp_listener(port) do
    Abyss.Transport.UDP.Unicast.listen(port,
      ip: {127, 0, 0, 1},
      reuseaddr: false,
      reuseport: false
    )
  end

  defp query(transport, port, name, type, source \\ {127, 0, 0, 1}) do
    with {:ok, wire} <- query_wire(transport, port, packet(name, type), 2_000, source) do
      {:ok, Message.from_iodata(wire)}
    end
  end

  defp query_wire(transport, port, packet, timeout \\ 2_000, source \\ {127, 0, 0, 1})

  defp query_wire(:udp, port, packet, timeout, source),
    do: Abyss.Client.send_recv({127, 0, 0, 1}, port, packet, timeout, source: source)

  defp query_wire(:tcp, port, packet, timeout, source) do
    with {:ok, socket} <-
           :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, ip: source], timeout) do
      :ok = :gen_tcp.send(socket, <<byte_size(packet)::16, packet::binary>>)

      result =
        with {:ok, <<length::16>>} <- :gen_tcp.recv(socket, 2, timeout),
             {:ok, wire} <- :gen_tcp.recv(socket, length, timeout) do
          {:ok, wire}
        end

      :gen_tcp.close(socket)
      result
    end
  end

  defp edns_packet(name, type, size) do
    message = Message.new() |> Message.add_question(Question.new(name, type, 1))
    message = %{message | header: %{message.header | arcount: 1}}
    DNS.to_iodata(message) <> DNS.to_iodata(EDNS0.new({size, 0, 0, 0, 0, []}))
  end

  defp fake_upstream(handler) do
    {:ok, pid} = FakeDnsServer.start_link({127, 0, 0, 1}, 0, handler)
    %{"address" => "127.0.0.1", "port" => FakeDnsServer.port(pid)}
  end

  defp forward(name, forwarders), do: %{"name" => name, "forwarders" => forwarders}

  defp config_record(name, type, data),
    do: %{"name" => name, "type" => type, "ttl" => 300, "data" => data}

  defp view(id, priority, recursion, rules) do
    view = %{"id" => id, "recursion_enabled" => recursion, "client_rules" => rules}
    if priority == nil, do: view, else: Map.put(view, "priority", priority)
  end

  defp view_network(action, networks),
    do: %{"action" => action, "kind" => "networks", "networks" => networks}

  defp upstream_reply(query, answers) do
    header = %{query.header | qr: 1, ra: 1, ancount: length(answers), arcount: 0}
    DNS.to_iodata(%Message{header: header, qdlist: query.qdlist, anlist: answers})
  end

  defp a_record(name, n), do: Record.new(name, <<1::16>>, <<1::16>>, 60, {10, 0, 0, n})

  defp packet(name, type) do
    Message.new()
    |> Message.add_question(Question.new(name, type, 1))
    |> DNS.to_iodata()
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, {_, port}} = :inet.sockname(socket)
    :gen_tcp.close(socket)
    port
  end

  defp service(port, policy \\ %{}) do
    config =
      Map.merge(
        %{"listen_address" => "127.0.0.1", "port" => port, "allow_query" => ["127.0.0.0/8"]},
        policy
      )

    %{
      "id" => "dns-primary",
      "type" => "dns",
      "desired_state" => "running",
      "config" => config,
      "resources" => ["zone-example"]
    }
  end

  defp resource(address, version \\ 1) do
    %{
      "id" => "zone-example",
      "type" => "dns_zone",
      "schema_version" => 1,
      "version" => version,
      "digest" => if(version == 1, do: "one", else: "two"),
      "content" => %{
        "name" => "example.com.",
        "records" => [
          %{
            "name" => "example.com.",
            "type" => "SOA",
            "ttl" => 3600,
            "data" => %{
              "mname" => "ns1.example.com.",
              "rname" => "hostmaster.example.com.",
              "serial" => 2_026_093_001,
              "refresh" => 3600,
              "retry" => 600,
              "expire" => 86400,
              "minimum" => 300
            }
          },
          %{
            "name" => "example.com.",
            "type" => "NS",
            "ttl" => 3600,
            "data" => %{"host" => "ns1.example.com."}
          },
          %{
            "name" => "ns1.example.com.",
            "type" => "A",
            "ttl" => 300,
            "data" => %{"address" => address}
          }
        ]
      }
    }
  end
end
