defmodule YellowDog.Worker.FlowAuditTest do
  use ExUnit.Case, async: false

  alias DNS.Message
  alias DNS.Message.Record
  alias YellowDog.{ConfigSpec, Worker}
  alias YellowDog.Worker.Dns.Log
  alias YellowDog.Worker.FlowAudit
  alias YellowDog.Worker.FlowAudit.Evidence
  alias YellowDog.Worker.ServiceManager
  alias YellowDog.Worker.Test.FakeDnsServer

  @loopback {127, 0, 0, 1}
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, plan} = ConfigSpec.decode(File.read!("examples/plan.toml"))
    dns_port = free_port()
    plan = put_in(plan, ["services", Access.at(0), "config", "port"], dns_port)

    pid =
      start_supervised!(
        {ServiceManager, worker_id: plan["worker_id"], source: nil, data_dir: dir}
      )

    {:ok, example} = ConfigSpec.decode(File.read!("examples/flow_audit.toml"))
    audit = Enum.find(example["services"], &(&1["type"] == "flow_audit"))
    audit = put_in(audit, ["config", "port"], free_port())
    %{manager: pid, plan: plan, audit: audit, port: audit["config"]["port"], dns: dns_port}
  end

  test "live UDP with DNS on the same Worker, opt-in and reversible without restarting DNS",
       ctx do
    %{manager: manager, port: port, plan: plan, dns: dns} = ctx
    assert {:ok, _} = Worker.submit_plan(plan, manager)
    assert {:error, :not_running} = Worker.flow_audit(manager)
    original = Worker.status(manager).services["dns-primary"].runtime_pid
    assert :ok = Log.configure(%{sample_rate: 0, categories: []}, 60)
    on_exit(&Log.reset/0)

    assert {:ok, _} = Worker.submit_plan(with_audit(plan, ctx.audit), manager)
    assert Worker.status(manager).services["dns-primary"].runtime_pid == original
    assert {:ok, %{"rows" => []}} = Worker.flow_audit(manager)
    query(dns)
    assert :ok = Abyss.Client.send(@loopback, port, template())
    assert :ok = Abyss.Client.send(@loopback, port, packet([{1, 100, 900}]))

    assert eventually(fn ->
             match?(
               {:ok,
                %{
                  "version" => 2,
                  "revision" => 2,
                  "dropped" => 0,
                  "rows" => [
                    %{
                      "device" => "desktop",
                      "peer" => "192.0.2.53",
                      "upload_bytes" => 100,
                      "download_bytes" => 900,
                      "flows" => 2,
                      "domains" => ["ns1.example.com"]
                    }
                  ]
                }},
               Worker.flow_audit(manager)
             )
           end)

    assert {:ok, _} = Worker.submit_plan(%{plan | "revision" => 3}, manager)
    assert {:error, :not_running} = Worker.flow_audit(manager)
    assert Worker.status(manager).services["dns-primary"].runtime_pid == original
    assert {:ok, socket} = :gen_udp.open(port, ip: @loopback, active: false)
    :gen_udp.close(socket)
    query(dns)
  end

  test "local acceptance distinguishes transport, templates and current matched traffic", ctx do
    assert %{error: :not_running} = Worker.flow_audit_check([], ctx.manager)
    assert {:ok, _} = Worker.submit_plan(with_audit(ctx.plan, ctx.audit), ctx.manager)
    check = fn -> Worker.flow_audit_check([], ctx.manager) end

    assert %{
             ingress: :no_datagrams,
             templates: 0,
             alias: :not_requested,
             revision: 2,
             captured_at_ms: since
           } = check.()

    assert :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 10, 20}]))
    assert eventually(fn -> check.().ingress == :waiting_for_template end)
    assert :ok = Abyss.Client.send(@loopback, ctx.port, template())
    assert eventually(fn -> check.().ingress == :waiting_for_data end)
    query(ctx.dns)
    assert :ok = Abyss.Client.send(@loopback, ctx.port, probe_packet())

    probe = %{
      client: "127.0.0.1",
      peer: "192.0.2.53",
      port: 443,
      domain: "ns1.example.com",
      since_ms: since
    }

    assert eventually(fn ->
             match?(
               %{probe: :matched_static},
               Worker.flow_audit_check([probe: probe], ctx.manager)
             )
           end)

    assert %{
             ingress: :decoded,
             templates: 2,
             probe: :matched_static,
             alias: :unavailable,
             counters: %{
               transport_received: 3,
               transport_dropped: 0,
               pending: 0,
               records: 2,
               missing_template: 1
             }
           } =
             result = Worker.flow_audit_check([probe: probe, gateway: true], ctx.manager)

    for private <- [probe.client, probe.peer, probe.domain, "desktop", ctx.tmp_dir] do
      refute Jason.encode!(result) =~ private
    end

    assert %{probe: :no_flow} =
             Worker.flow_audit_check([probe: %{probe | port: 8443}], ctx.manager)

    assert %{probe: :invalid_baseline} =
             Worker.flow_audit_check([probe: %{probe | since_ms: 1}], ctx.manager)

    assert %{error: :invalid_options} =
             Worker.flow_audit_check([probe: %{probe | port: 0}], ctx.manager)

    assert %{error: :invalid_options} = Worker.flow_audit_check([write: true], ctx.manager)

    assert %{probe: :no_matching_dns} =
             Worker.flow_audit_check([probe: %{probe | domain: "other.example"}], ctx.manager)

    assert %{ingress: :decoded} = check.()

    # A diagnostic read sees fresh input drops but must not acknowledge them
    # on behalf of the next normal snapshot.
    pid = Worker.status(ctx.manager).services[ctx.audit["id"]].runtime_pid
    {^pid, ref} = :sys.get_state(pid).target
    :atomics.add(ref, 2, 1)
    assert %{dns: :degraded, counters: %{overload: 1}} = check.()
    assert :sys.get_state(pid).previous_loss == 0
    assert {:ok, %{"dns_status" => "degraded"}} = Worker.flow_audit(ctx.manager)
    assert :sys.get_state(pid).previous_loss == 1
  end

  test "shared cache hits produce per-client evidence, a third client inherits no candidate",
       ctx do
    owner = self()

    {:ok, upstream} =
      FakeDnsServer.start(@loopback, 0, fn query ->
        send(owner, :upstream)
        a = Record.new("cached.test.", 1, 1, 60, {192, 0, 2, 53})
        header = %{query.header | qr: 1, ra: 1, ancount: 1, arcount: 0}
        DNS.to_iodata(%Message{header: header, qdlist: query.qdlist, anlist: [a]})
      end)

    on_exit(fn -> if Process.alive?(upstream), do: GenServer.stop(upstream) end)

    forward = %{
      "name" => "cached.test.",
      "forwarders" => [%{"address" => "127.0.0.1", "port" => FakeDnsServer.port(upstream)}]
    }

    plan = put_in(ctx.plan, ["services", Access.at(0), "config", "forward_zones"], [forward])
    assert {:ok, _} = Worker.submit_plan(with_audit(plan, ctx.audit), ctx.manager)
    query(ctx.dns, "cached.test.", 1)
    assert_receive :upstream
    query(ctx.dns, "cached.test.", 2)
    refute_receive :upstream, 20
    :ok = Abyss.Client.send(@loopback, ctx.port, template())
    :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 101, 0}, {2, 102, 0}, {3, 103, 0}]))

    assert eventually(fn ->
             {:ok, %{"rows" => rows}} = Worker.flow_audit(ctx.manager)

             Map.new(rows, &{&1["device"], &1["domains"]}) ==
               %{"desktop" => ["cached.test"], "127.0.0.2" => ["cached.test"], "127.0.0.3" => []}
           end)
  end

  test "a delayed repair cannot restart reconciliation for a replaced collector", ctx do
    controller =
      start_supervised!({YellowDog.Worker.ServiceController, observer: self()},
        restart: :temporary
      )

    assert :ok = YellowDog.Worker.ServiceController.apply(controller, ctx.audit, [])
    original = YellowDog.Worker.ServiceController.status(controller).runtime_pid
    Process.exit(original, :kill)
    assert_receive {:repair_service, ^controller}, 2000
    send(controller, {:repair, original})
    assert :ok = YellowDog.Worker.ServiceController.apply(controller, ctx.audit, [])
    send(controller, {:repair, original})

    assert %{ready: true, runtime_pid: current} =
             YellowDog.Worker.ServiceController.status(controller)

    refute current == original
    refute_received {:repair_service, ^controller}
  end

  test "offline recovery restores collector settings without observations or templates", ctx do
    assert {:ok, _} = Worker.submit_plan(with_audit(ctx.plan, ctx.audit), ctx.manager)
    query(ctx.dns)
    :ok = Abyss.Client.send(@loopback, ctx.port, template())
    :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 123, 456}]))

    assert eventually(fn ->
             match?(
               {:ok, %{"rows" => [%{"domains" => ["ns1.example.com"]}]}},
               Worker.flow_audit(ctx.manager)
             )
           end)

    stop_supervised!(ServiceManager)

    restored =
      start_supervised!(
        {ServiceManager, worker_id: ctx.plan["worker_id"], source: nil, data_dir: ctx.tmp_dir}
      )

    assert Worker.status(restored).origin == :snapshot
    assert {:ok, %{"rows" => [], "revision" => 2, "dropped" => 0}} = Worker.flow_audit(restored)
    :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 123, 456}]))

    assert eventually(fn ->
             match?(
               %{missing_template: 1},
               Worker.status(restored).services["audit"].active.counters
             )
           end)

    :ok = Abyss.Client.send(@loopback, ctx.port, template())
    :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 1, 2}]))

    assert eventually(fn ->
             match?(
               {:ok,
                %{
                  "rows" => [
                    %{
                      "device" => "desktop",
                      "domains" => [],
                      "upload_bytes" => 1,
                      "download_bytes" => 2
                    }
                  ]
                }},
               Worker.flow_audit(restored)
             )
           end)
  end

  test "a stalled OPNsense handshake never blocks collection and is cancelled on stop", ctx do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: @loopback])
    {:ok, port} = :inet.port(listener)
    path = Path.join(ctx.tmp_dir, "flow-audit-opnsense.json")
    config = %{url: "https://127.0.0.1:#{port}", key: "lab", secret: "fixture-secret"}
    File.write!(path, Jason.encode!(config))
    File.chmod!(path, 0o600)
    audit = put_in(ctx.audit, ["config", "lease_source"], "opnsense")
    assert {:ok, _} = Worker.submit_plan(with_audit(ctx.plan, audit), ctx.manager)
    pid = Worker.status(ctx.manager).services["audit"].runtime_pid
    assert {:ok, first} = :gen_tcp.accept(listener, 3_000)
    assert {:ok, _hello} = :gen_tcp.recv(first, 0, 2_000)
    assert %{poll: {%Task{ref: ref, pid: task}, _}} = :sys.get_state(pid)
    send(pid, :prune)
    assert %{poll: {%Task{ref: ^ref}, _}} = :sys.get_state(pid)

    assert {:ok, %{"lease_status" => "unavailable", "dns_status" => "degraded"}} =
             Worker.flow_audit(ctx.manager)

    query(ctx.dns)
    assert :ok = Abyss.Client.send(@loopback, ctx.port, template())
    assert :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 100, 900}]))
    assert eventually(fn -> match?(%{"rows" => [_]}, FlowAudit.snapshot(pid)) end)
    send(pid, {:poll_timeout, ref})
    assert %{poll: nil} = :sys.get_state(pid)
    refute Process.alive?(task)
    :gen_tcp.close(first)

    send(pid, :prune)
    assert {:ok, second} = :gen_tcp.accept(listener, 3_000)
    assert %{poll: {%Task{pid: next}, _}} = :sys.get_state(pid)
    send(pid, {ref, {:ok, []}})
    send(pid, {:poll_timeout, ref})
    assert %{poll: {%Task{pid: ^next}, _}} = :sys.get_state(pid)
    assert FlowAudit.snapshot(pid)["lease_status"] == "unavailable"
    refute inspect(:sys.get_state(pid)) =~ "fixture-secret"
    assert {:ok, _} = Worker.submit_plan(%{ctx.plan | "revision" => 3}, ctx.manager)
    refute Process.alive?(next)
    query(ctx.dns)
    :gen_tcp.close(second)
    :gen_tcp.close(listener)
  end

  test "a local lease snapshot refreshes during collection and exact UDP retries count once",
       ctx do
    audit =
      update_in(
        ctx.audit,
        ["config"],
        &Map.merge(&1, %{
          "lease_source" => "local",
          "upload_threshold_bytes" => 5000,
          "quiet_end_utc" => 0
        })
      )

    assert {:ok, _} = Worker.submit_plan(with_audit(ctx.plan, audit), ctx.manager)

    assert {:ok, %{"lease_status" => "unavailable", "dns_status" => "degraded"}} =
             Worker.flow_audit(ctx.manager)

    pid = Worker.status(ctx.manager).services["audit"].runtime_pid
    mac = "02:00:00:00:00:10"

    lease = %{
      "ip" => "127.0.0.2",
      "mac" => mac,
      "starts_at_ms" => System.system_time(:millisecond) - 180_000,
      "expires_at_ms" => System.system_time(:millisecond) + 600_000
    }

    path = Path.join(ctx.tmp_dir, "flow-audit-leases.json")
    File.write!(path, Jason.encode!([lease]))
    send(pid, :prune)

    assert {:ok, %{"lease_status" => "ready", "dns_status" => "warming"}} =
             Worker.flow_audit(ctx.manager)

    wire = periodic()
    for _ <- 1..2, do: :ok = Abyss.Client.send(@loopback, ctx.port, wire)

    assert eventually(fn ->
             Worker.status(ctx.manager).services["audit"].active.counters[:duplicate_packet] == 1
           end)

    assert {:ok,
            %{
              "alerts" => alerts,
              "rows" => [
                %{"identity" => "lease", "device" => device, "upload_bytes" => 6000, "flows" => 6}
              ]
            } = snapshot} = Worker.flow_audit(ctx.manager)

    assert String.starts_with?(device, "dhcp-")
    assert Enum.sort(Enum.map(alerts, & &1["kind"])) == ["asymmetric_upload", "beaconing"]
    assert Enum.all?(alerts, &(&1["device"] == device))
    refute Jason.encode!(snapshot) =~ mac
    File.write!(path, "{")
    send(pid, :prune)

    assert {:ok,
            %{
              "lease_status" => "invalid",
              "dns_status" => "degraded",
              "rows" => [%{"device" => ^device}]
            }} =
             Worker.flow_audit(ctx.manager)

    assert Worker.status(ctx.manager).services["audit"].runtime_pid == pid
    query(ctx.dns)
  end

  test "bad exporter and malformed packets cannot install a template or suppress DNS", ctx do
    assert {:ok, _} = Worker.submit_plan(with_audit(ctx.plan, ctx.audit), ctx.manager)
    :ok = Abyss.Client.send(@loopback, ctx.port, template(), source: {127, 0, 0, 2})
    :ok = Abyss.Client.send(@loopback, ctx.port, <<1, 2>>)
    :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 5, 5}]))

    assert eventually(fn ->
             counts = Worker.status(ctx.manager).services["audit"].active.counters
             match?(%{unauthorized_exporter: 1, invalid_packet: 1, missing_template: 1}, counts)
           end)

    assert {:ok, %{"rows" => [], "dropped" => 3}} = Worker.flow_audit(ctx.manager)
    query(ctx.dns)
  end

  test "failed binding rolls back the whole target, preserving DNS", ctx do
    assert {:ok, _} = Worker.submit_plan(ctx.plan, ctx.manager)
    original = Worker.status(ctx.manager).services["dns-primary"].runtime_pid
    {:ok, socket} = :gen_udp.open(ctx.port, ip: @loopback, active: false)
    assert {:error, _} = Worker.submit_plan(with_audit(ctx.plan, ctx.audit), ctx.manager)
    :gen_udp.close(socket)
    state = Worker.status(ctx.manager)
    assert state.desired["revision"] == 1
    assert state.services["dns-primary"].runtime_pid == original
    assert {:error, :not_running} = Worker.flow_audit(ctx.manager)
    query(ctx.dns)
  end

  test "service repair rebinds the collector and clears observations without restarting DNS",
       ctx do
    assert {:ok, _} = Worker.submit_plan(with_audit(ctx.plan, ctx.audit), ctx.manager)
    state = Worker.status(ctx.manager)
    audit = state.services["audit"].runtime_pid
    Process.exit(audit, :kill)

    assert eventually(fn ->
             current = Worker.status(ctx.manager)
             current.ready and current.services["audit"].runtime_pid != audit
           end)

    assert Worker.status(ctx.manager).services["dns-primary"].runtime_pid ==
             state.services["dns-primary"].runtime_pid

    query(ctx.dns)
    :ok = Abyss.Client.send(@loopback, ctx.port, template())
    :ok = Abyss.Client.send(@loopback, ctx.port, packet([{1, 12, 34}]))

    assert eventually(fn ->
             match?(
               {:ok, %{"rows" => [%{"domains" => ["ns1.example.com"]}]}},
               Worker.flow_audit(ctx.manager)
             )
           end)
  end

  test "evidence follows the CNAME chain, excludes unrelated answers, truncation and failed sends" do
    table = :ets.new(:observer, [:set])
    :ets.insert(table, {:observer, {self(), :atomics.new(3, [])}})
    trace = %{response: %{tc: 0}, query: %{qname: "Test.EXAMPLE.", qtype: 1}, client: @loopback}

    answers = [
      Record.new("test.example.", 5, 1, 10, "cdn.example."),
      Record.new("cdn.example.", 1, 1, 120, {192, 0, 2, 3}),
      Record.new("unrelated.example.", 1, 1, 120, {192, 0, 2, 4})
    ]

    result = {0, 0, 1, answers, [], []}
    prepared = Evidence.prepare(table, trace, result)
    Evidence.finish(prepared, :send_failed)

    Evidence.finish(
      Evidence.prepare(table, put_in(trace, [:response, :tc], 1), result),
      :handed_off
    )

    refute_received {:input, _}
    Evidence.finish(prepared, :sent)
    assert_received {:input, {:dns, @loopback, "test.example", [{{192, 0, 2, 3}, 10}], _}}
    :ets.delete(table)
    assert Evidence.prepare(table, trace, result) == trace
  end

  test "AAAA answers respect the query type and cyclic aliases cannot leak an address" do
    table = :ets.new(:observer, [:set])
    :ets.insert(table, {:observer, {self(), :atomics.new(3, [])}})
    trace = %{response: %{tc: 0}, query: %{qname: "v6.example.", qtype: 28}, client: @loopback}
    peer = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}

    answers = [
      Record.new("v6.example.", 28, 1, 30, peer),
      Record.new("v6.example.", 1, 1, 30, {192, 0, 2, 7})
    ]

    trace2 = Evidence.prepare(table, trace, {0, 0, 1, answers, [], []})
    Evidence.finish(trace2, :sent)
    assert_received {:input, {:dns, @loopback, "v6.example", [{^peer, 30}], _}}

    cycle = [
      Record.new("v6.example.", 5, 1, 60, "alias.example."),
      Record.new("alias.example.", 5, 1, 60, "v6.example.") | answers
    ]

    assert Evidence.prepare(table, trace, {0, 0, 1, cycle, [], []}) == trace
  end

  test "bounded admission does not block on the analyzer" do
    counters = :atomics.new(3, [])
    for _ <- 1..1000, do: FlowAudit.offer({self(), counters}, :test)
    assert :atomics.get(counters, 1) == 512
    assert :atomics.get(counters, 2) == 488
  end

  defp with_audit(plan, audit),
    do: %{plan | "revision" => 2, "services" => plan["services"] ++ [audit]}

  defp query(port, name \\ "ns1.example.com.", client \\ 1) do
    wire =
      Message.new() |> Message.add_question(Message.Question.new(name, 1, 1)) |> DNS.to_iodata()

    assert {:ok, reply} =
             Abyss.Client.send_recv(@loopback, port, wire, 1000, source: {127, 0, 0, client})

    assert [%{data: %{data: {192, 0, 2, 53}}}] = Message.from_iodata(reply).anlist
  end

  defp probe_packet do
    fields = [{8, 4}, {12, 4}, {1, 4}, {2, 4}, {4, 1}, {22, 4}, {21, 4}, {7, 2}, {11, 2}, {6, 1}]
    spec = for {k, n} <- fields, into: <<>>, do: <<k::16, n::16>>
    # Round up the second so a sub-second test starts after the baseline.
    second = div(System.system_time(:millisecond) + 999, 1000)

    <<9::16, 3::16, 2000::32, second::32, 3::32, 0::32, 0::16, 48::16, 257::16, 10::16,
      spec::binary, 257::16, 64::16, 127, 0, 0, 1, 192, 0, 2, 53, 100::32, 1::32, 6, 2000::32,
      2000::32, 40010::16, 443::16, 2, 192, 0, 2, 53, 127, 0, 0, 1, 200::32, 1::32, 6, 2000::32,
      2000::32, 443::16, 40010::16, 18>>
  end

  defp periodic do
    fields = [{8, 4}, {12, 4}, {1, 4}, {2, 4}, {4, 1}, {22, 4}, {21, 4}, {7, 2}, {11, 2}, {6, 1}]
    spec = for {k, n} <- fields, into: <<>>, do: <<k::16, n::16>>

    rows =
      for i <- 0..5, into: <<>> do
        at = 5_000 + 12_000 * i

        <<127, 0, 0, 2, 203, 0, 113, 7, 1_000::32, 10::32, 6, at::32, at::32, 40000 + i::16,
          443::16, 2>>
      end

    <<9::16, 7::16, 65000::32, System.system_time(:second)::32, 3::32, 0::32, 0::16, 48::16,
      257::16, 10::16, spec::binary, 257::16, 184::16, rows::binary>>
  end

  defp template do
    fields = [{8, 4}, {12, 4}, {1, 4}, {2, 4}, {4, 1}, {22, 4}, {21, 4}]
    body = for {id, size} <- fields, into: <<>>, do: <<id::16, size::16>>

    <<9::16, 1::16, 1000::32, System.system_time(:second)::32, 1::32, 0::32, 0::16, 36::16,
      256::16, 7::16, body::binary>>
  end

  defp packet(pairs) do
    data =
      for {host, up, down} <- pairs, into: <<>> do
        <<127, 0, 0, host, 192, 0, 2, 53, up::32, 1::32, 6, 1000::32, 1000::32, 192, 0, 2, 53,
          127, 0, 0, host, down::32, 1::32, 6, 1000::32, 1000::32>>
      end

    padding = Integer.mod(-byte_size(data), 4)

    <<9::16, length(pairs) * 2::16, 1000::32, System.system_time(:second)::32, 2::32, 0::32,
      256::16, byte_size(data) + padding + 4::16, data::binary, 0::size(padding)-unit(8)>>
  end

  defp free_port do
    {:ok, sock} = :gen_udp.open(0, ip: @loopback, active: false)
    {:ok, port} = :inet.port(sock)
    :gen_udp.close(sock)
    port
  end

  defp eventually(fun, left \\ 150)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, left) do
    if fun.() do
      true
    else
      Process.sleep(20)
      eventually(fun, left - 1)
    end
  end
end
