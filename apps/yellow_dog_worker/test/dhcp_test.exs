defmodule YellowDog.Worker.DhcpTest do
  use ExUnit.Case, async: false
  alias YellowDog.Worker.{FileOps, ServiceManager}
  alias YellowDog.ConfigSpec
  alias YellowDog.Worker.Dhcp.Ingress
  @v4 {127, 0, 0, 1}
  @v6 {0, 0, 0, 0, 0, 0, 0, 1}
  @fixture Path.expand("../../yellow_dog_config_spec/test/fixtures/standalone_dhcp.toml", __DIR__)

  defmodule Barrier do
    defdelegate write_synced(path, bytes), to: FileOps
    defdelegate sync_path(path), to: FileOps
    defdelegate read(path), to: FileOps
    defdelegate remove(path), to: FileOps

    def rename(src, dst) do
      if Path.basename(dst) == "current" and not Process.get(:blocked, false) do
        Process.put(:blocked, true)
        send(Process.whereis(__MODULE__), {:before_pointer, self()})

        receive do
          :commit -> FileOps.rename(src, dst)
          :fail -> {:error, :eio}
        after
          5_000 -> {:error, :timeout}
        end
      else
        FileOps.rename(src, dst)
      end
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "dhcp-worker-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, plan} = ConfigSpec.decode(File.read!(@fixture))
    {c4, v4} = listener(@v4)
    {c6, v6} = listener(@v6)

    plan =
      plan
      |> put_in(
        ["services", Access.at(0), "config"],
        Map.merge(hd(plan["services"])["config"], v4)
      )
      |> put_in(
        ["services", Access.at(1), "config"],
        Map.merge(List.last(plan["services"])["config"], v6)
      )

    source = Path.join(dir, "plan.toml")
    {:ok, bytes} = ConfigSpec.encode(plan)
    File.write!(source, bytes)
    %{dir: Path.join(dir, "data"), source: source, plan: plan, c4: c4, c6: c6}
  end

  defp listener(ip) do
    family = if ip == @v4, do: :inet, else: :inet6
    opts = [:binary, family, active: false, ip: ip]
    {:ok, sock} = :gen_udp.open(0, opts)
    {:ok, server} = :gen_udp.open(0, opts)
    {:ok, {_, port}} = :inet.sockname(server)
    :gen_udp.close(server)
    {:ok, {_, client}} = :inet.sockname(sock)
    addr = to_string(:inet.ntoa(ip))

    {{sock, ip, port},
     %{
       "interface" => "lo",
       "port" => port,
       "client_port" => client,
       "server_id" => addr,
       "listen_address" => addr
     }}
  end

  defp manager(ctx, ops \\ FileOps) do
    start_supervised!(
      {ServiceManager,
       worker_id: "lan-node", source: ctx.source, data_dir: ctx.dir, file_ops: ops},
      id: make_ref(),
      restart: :temporary
    )
  end

  defp send_packet({sock, ip, port}, bytes), do: :gen_udp.send(sock, ip, port, bytes)

  defp exchange({sock, ip, port} = client, bytes) do
    assert :ok = send_packet(client, bytes)
    assert {:ok, {^ip, ^port, reply}} = :gen_udp.recv(sock, 0, 2_000)
    reply
  end

  defp silent({sock, _, _} = client, bytes) do
    assert :ok = send_packet(client, bytes)
    assert {:error, :timeout} = :gen_udp.recv(sock, 0, 150)
  end

  # Independent wire fixtures exercise the actual Abyss endpoint and codec.
  defp v4(type, client \\ 7) do
    options = if type in [3, 4], do: <<50, 4, 192, 168, 1, 100, 54, 4, 127, 0, 0, 1>>, else: <<>>

    <<1, 1, 6, 0, 123::32, 0::32, 0::128, 2, 3, 4, 5, 6, client, 0::80, 0::512, 0::1024, 99, 130,
      83, 99, 53, 1, type, options::binary, 255>>
  end

  defp v6(type, server \\ <<>>, client \\ 7) do
    id = if server == <<>>, do: <<>>, else: <<2::16, 18::16, server::binary>>

    address =
      if type == 9,
        do: <<5::16, 24::16, 0xFD00::16, 1::16, 0::80, 0x100::16, 0::64>>,
        else: <<>>

    <<type, 0, 0, type, 1::16, 10::16, 3::16, 1::16, 2, 3, 4, 5, 6, client, id::binary, 3::16,
      12 + byte_size(address)::16, 7::32, 0::64, address::binary>>
  end

  defp acquire(ctx) do
    for {type, response} <- [{1, 2}, {3, 5}] do
      assert {:ok, msg} = DHCPv4.Message.decode(exchange(ctx.c4, v4(type)))
      assert msg.yiaddr == {192, 168, 1, 100}
      assert hd(msg.options).value == <<response>>
    end

    assert <<2, 0, 0, 1, 2::16, 18::16, duid::binary-size(18), _::binary>> =
             exchange(ctx.c6, v6(1))

    assert <<7, 0, 0, 3, 2::16, 18::16, ^duid::binary-size(18), 1::16, 10::16, _::80, 3::16,
             40::16, 7::32, _::64, 5::16, 24::16, 0xFD00::16, 1::16, 0::80, 0x100::16,
             preferred::32, valid::32,
             _::binary>> =
             exchange(ctx.c6, v6(3, duid))

    assert valid in 1..3600 and preferred == max(0, valid - 1800)
    duid
  end

  test "usable interfaces require carrier, the server address and link-local IPv6" do
    props = [flags: [:up, :running], addr: @v4, addr: @v6]
    assert Ingress.usable?(props, @v4)
    refute Ingress.usable?(props, @v6)
    refute Ingress.usable?(props, {192, 0, 2, 1})
    refute Ingress.usable?(Keyword.put(props, :flags, [:up]), @v4)
    refute Ingress.usable?(Keyword.put(props, :flags, [:running]), @v4)
    assert Ingress.usable?([{:addr, {0xFE80, 0, 0, 0, 0, 0, 0, 1}} | props], @v6)
  end

  test "a slow writer does not discard the next queued client", ctx do
    manager = manager(ctx)
    assert %{ready: true, services: services} = ServiceManager.status(manager)
    writer = services["lan4"].runtime_pid
    {socket, ip, port} = ctx.c4

    # Emulate a slow lease commit inside the five-second writer budget.
    # An earlier callback watchdog used to discard the whole endpoint queue.
    assert {:ok, _} = DHCPv4.Message.decode(exchange(ctx.c4, v4(1)))
    :ok = :sys.suspend(writer)

    try do
      :ok = send_packet(ctx.c4, v4(3))
      :ok = send_packet(ctx.c4, v4(1, 8))
      assert {:error, :timeout} = :gen_udp.recv(socket, 0, 1_250)
    after
      :sys.resume(writer)
    end

    for type <- [5, 2] do
      assert {:ok, {^ip, ^port, bytes}} = :gen_udp.recv(socket, 0, 2_000)
      assert {:ok, message} = DHCPv4.Message.decode(bytes)
      assert hd(message.options).value == <<type>>
    end
  end

  test "a changed index revokes the old listener and restores the same dual-stack writer", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    duid = acquire(ctx)
    runtime = ServiceManager.status(pid).services["lan6"].runtime_pid
    original = :sys.get_state(runtime).listener

    # Loopback has no automatic probes and always resolves to index nil.
    # Emulate a previous generation whose interface had another index.
    :sys.replace_state(runtime, &put_in(&1, [:listener, :index], 100))
    send(runtime, :check_interface)

    assert %{ready: false, error: :dhcp_interface_unavailable, leases: 1} =
             YellowDog.Worker.Dhcp.status(runtime)

    silent(ctx.c6, v6(1))
    assert {:error, :not_running} = YellowDog.Worker.dhcp_leases("dhcpv6", %{}, pid)
    assert ServiceManager.status(pid).services["lan4"].ready

    assert %{ready: true, runtime_pid: ^runtime} = await_ready(pid, "lan6", 100)
    refute Process.alive?(original.pid)
    assert :drop = GenServer.call(runtime, {:packet, original.token, @v6, v6(1)})
    assert duid == acquire(ctx)
  end

  test "stopping during an interface outage prevents local recovery", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    writer = ServiceManager.status(pid).services["lan4"].runtime_pid
    :sys.replace_state(writer, &put_in(&1, [:listener, :index], 100))
    send(writer, :check_interface)
    refute YellowDog.Worker.Dhcp.status(writer).ready
    plan = put_in(ctx.plan, ["services", Access.at(0), "desired_state"], "stopped")
    assert {:ok, :committed} = ServiceManager.submit_plan(pid, plan)
    refute Process.alive?(writer)
    silent(ctx.c4, v4(1))
    assert ServiceManager.status(pid).ready
  end

  defp await_ready(_, _, 0), do: flunk("DHCP listener did not recover")

  defp await_ready(pid, id, attempts) do
    case ServiceManager.status(pid).services[id] do
      %{ready: true} = service ->
        service

      _ ->
        Process.sleep(50)
        await_ready(pid, id, attempts - 1)
    end
  end

  test "dynamic capacity excludes reservations, exclusions and distinct unexpired holds", ctx do
    pid = manager(ctx)
    assert %{ready: true, services: services} = ServiceManager.status(pid)
    assert %{capacity: 99, available: 99, packets: 0} = services["lan4"].active
    assert %{capacity: 256, available: 256} = services["lan6"].active
    duid = acquire(ctx)
    # The same IP now appears in both the offer and lease maps.
    exchange(ctx.c4, v4(1))
    silent(ctx.c4, <<1, 2, 3>>)
    second_offers(ctx, duid, 8)
    services = ServiceManager.status(pid).services

    assert %{
             available: 97,
             offers: 2,
             leases: 1,
             packets: 5,
             dropped_packets: 1,
             persistence_errors: 0,
             max_latency_us: peak
           } = services["lan4"].active

    assert peak > 0

    assert %{available: 254, offers: 1, leases: 1, packets: 3, dropped_packets: 0} =
             services["lan6"].active

    silent(ctx.c4, v4(4))

    assert %{available: 97, declined: 1, dropped_packets: 1} =
             ServiceManager.status(pid).services["lan4"].active
  end

  test "both families stay silent until durable plan commit, restore and stop together", ctx do
    Process.register(self(), Barrier)
    pid = manager(ctx, Barrier)
    assert_receive {:before_pointer, store}, 10_000
    silent(ctx.c4, v4(1))
    silent(ctx.c6, v6(1))
    send(store, :commit)
    assert %{ready: true} = ServiceManager.status(pid)
    duid = acquire(ctx)
    assert :ok = GenServer.stop(pid)
    restored = manager(ctx)
    assert %{ready: true, origin: :snapshot, services: services} = ServiceManager.status(restored)
    for id <- ~w(lan4 lan6), do: assert(%{leases: 1, offers: 0} = services[id].active)

    assert <<7, 0, 0, 5, 2::16, 18::16, ^duid::binary-size(18), _::binary>> =
             exchange(ctx.c6, v6(5, duid))

    stopped = put_in(ctx.plan, ["services", Access.all(), "desired_state"], "stopped")
    assert {:ok, :committed} = ServiceManager.submit_plan(restored, stopped)
    silent(ctx.c4, v4(1))
    silent(ctx.c6, v6(1))
    assert {:ok, :committed} = ServiceManager.reload(restored)
    assert ServiceManager.status(restored).ready
  end

  test "failed configuration commit does not expose candidate pools", ctx do
    Process.register(self(), Barrier)
    pid = manager(ctx, Barrier)
    assert_receive {:before_pointer, store}, 10_000
    silent(ctx.c4, v4(1))
    silent(ctx.c6, v6(1))
    send(store, :fail)
    refute ServiceManager.status(pid).ready
    silent(ctx.c4, v4(1))
    silent(ctx.c6, v6(1))
  end

  test "managed plans expose only committed live leases and recover offline", ctx do
    managed = manager(%{ctx | source: nil})
    assert {:error, :not_running} = YellowDog.Worker.dhcp_leases("dhcpv4", %{}, managed)

    plan =
      put_in(ctx.plan, ["services", Access.at(0), "config", "reservations"], [
        %{"mac" => "02:03:04:05:06:07", "ip" => "192.168.1.100"}
      ])

    assert {:ok, :committed} = ServiceManager.submit_plan(managed, plan)
    exchange(ctx.c4, v4(1))

    assert {:ok, %{"leases" => [], "total" => 0}} =
             YellowDog.Worker.dhcp_leases("dhcpv4", %{}, managed)

    acquire(ctx)
    assert %{capacity: 98, available: 98} = ServiceManager.status(managed).services["lan4"].active

    assert {:ok, %{"leases" => [lease], "total" => 1, "service_id" => "lan4"}} =
             YellowDog.Worker.dhcp_leases("dhcpv4", %{"limit" => 1, "q" => " 02:03 "}, managed)

    assert %{"ip" => "192.168.1.100", "reserved" => true, "client" => "02:03:04:05:06:07"} = lease
    assert lease["expires_at"] > System.system_time(:second)

    assert {:ok, %{"leases" => [], "total" => 1}} =
             YellowDog.Worker.dhcp_leases("dhcpv4", %{"page" => 2, "limit" => 1}, managed)

    for bad <- [%{"limit" => 101}, %{"q" => false}, %{"client" => 12}, %{"page" => 0}] do
      assert {:error, :invalid_query} = YellowDog.Worker.dhcp_leases("dhcpv4", bad, managed)
    end

    GenServer.stop(managed)
    restored = manager(%{ctx | source: nil})
    assert %{ready: true, origin: :snapshot} = ServiceManager.status(restored)

    assert {:ok,
            %{
              "leases" => [
                %{
                  "ip" => "fd00:1::100",
                  "client" => "00030001020304050607/7",
                  "reserved" => false
                }
              ],
              "revision" => 1,
              "type" => "dhcpv6"
            }} =
             YellowDog.Worker.dhcp_leases("dhcpv6", %{"q" => "FD00"}, restored)

    stopped =
      put_in(plan, ["services", Access.all(), "desired_state"], "stopped")
      |> Map.put("revision", 2)

    assert {:ok, :committed} = ServiceManager.submit_plan(restored, stopped)
    assert {:error, :not_running} = YellowDog.Worker.dhcp_leases("dhcpv6", %{}, restored)
  end

  defp second_offers(ctx, duid, client) do
    assert {:ok, %{yiaddr: {192, 168, 1, 101}}} =
             DHCPv4.Message.decode(exchange(ctx.c4, v4(1, client)))

    assert <<2, 0, 0, 1, 2::16, 18::16, ^duid::binary-size(18), 1::16, 10::16, _::80, 3::16,
             40::16, 7::32, _::64, 5::16, 24::16, 0xFD00::16, 1::16, 0::80, 0x101::16,
             _::binary>> = exchange(ctx.c6, v6(1, <<>>, client))
  end

  defp leases(pid) do
    for family <- ~w(dhcpv4 dhcpv6) do
      assert {:ok, %{"leases" => [lease], "total" => 1}} =
               YellowDog.Worker.dhcp_leases(family, %{}, pid)

      lease
    end
  end

  @tag capture_log: true
  test "a killed manager loses offers but restores both grants offline without reallocation",
       ctx do
    offline = %{ctx | source: nil}
    pid = manager(offline)
    assert {:ok, :committed} = ServiceManager.submit_plan(pid, ctx.plan)
    duid = acquire(ctx)
    confirmed = leases(pid)
    second_offers(ctx, duid, 8)

    monitors =
      for {_, service} <- ServiceManager.status(pid).services do
        assert %{leases: 1, offers: 1} = service.active
        Process.monitor(service.runtime_pid)
      end

    Process.exit(pid, :kill)
    for ref <- monitors, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)
    silent(ctx.c4, v4(1))
    silent(ctx.c6, v6(1))

    restored = manager(offline)
    assert %{ready: true, origin: :snapshot, services: services} = ServiceManager.status(restored)
    for id <- ~w(lan4 lan6), do: assert(%{leases: 1, offers: 0} = services[id].active)
    assert leases(restored) == confirmed
    second_offers(ctx, duid, 9)
    assert duid == acquire(ctx)
    assert leases(restored) == confirmed
  end

  @tag capture_log: true
  test "each writer can crash and repair without restarting the other family", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    duid = acquire(ctx)
    confirmed = leases(pid)

    for {id, peer} <- [{"lan4", "lan6"}, {"lan6", "lan4"}] do
      before = ServiceManager.status(pid).services
      writer = before[id].runtime_pid
      Process.exit(writer, :kill)
      assert %{leases: 1, offers: 0} = await_repair(pid, id, writer, 100)
      assert ServiceManager.status(pid).services[peer].runtime_pid == before[peer].runtime_pid
      assert leases(pid) == confirmed
      assert duid == acquire(ctx)
    end
  end

  test "DECLINE quarantine survives an offline restart for both families", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    duid = acquire(ctx)

    silent(ctx.c4, v4(4))

    assert <<7, 0, 0, 9, 2::16, 18::16, ^duid::binary-size(18), 1::16, 10::16, _::80, 13::16,
             2::16, 0::16>> = exchange(ctx.c6, v6(9, duid))

    assert :ok = GenServer.stop(pid)
    restored = manager(%{ctx | source: nil})
    assert %{ready: true, services: services} = ServiceManager.status(restored)
    for id <- ~w(lan4 lan6), do: assert(%{leases: 0, declined: 1} = services[id].active)
    second_offers(ctx, duid, 8)
  end

  test "upgrading existing family snapshots adds markers without rewriting grants", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    duid = acquire(ctx)
    confirmed = leases(pid)
    assert :ok = GenServer.stop(pid)

    # P1 stored the same leases.v1 format but no family markers.
    snapshots =
      for family <- ~w(dhcpv4 dhcpv6) do
        marker = Path.join(ctx.dir, family <> ".initialized")
        path = Path.join([ctx.dir, family, "leases.v1"])
        File.rm!(marker)
        {marker, path, File.read!(path)}
      end

    restored = manager(%{ctx | source: nil})
    assert %{ready: true, origin: :snapshot} = ServiceManager.status(restored)
    assert leases(restored) == confirmed

    for {marker, path, bytes} <- snapshots do
      assert File.read!(marker) == ""
      assert File.read!(path) == bytes
    end

    assert duid == acquire(ctx)
  end

  for {family, id, damage} <- [
        {"dhcpv4", "lan4", :missing_file},
        {"dhcpv6", "lan6", :truncated_file},
        {"dhcpv4", "lan4", :missing_directory},
        {"dhcpv6", "lan6", :missing_directory}
      ] do
    @tag capture_log: true, family: family, service_id: id, damage: damage
    test "#{family} #{damage} prevents dual-stack replies until the original state returns",
         ctx do
      pid = manager(ctx)
      assert ServiceManager.status(pid).ready
      duid = acquire(ctx)
      confirmed = leases(pid)
      assert :ok = GenServer.stop(pid)

      dir = Path.join(ctx.dir, ctx.family)
      path = if ctx.damage == :missing_directory, do: dir, else: Path.join(dir, "leases.v1")
      File.rename!(path, path <> ".saved")
      if ctx.damage == :truncated_file, do: File.write!(path, "truncated")

      offline = manager(%{ctx | source: nil})

      assert %{ready: false, origin: :snapshot, services: services} =
               ServiceManager.status(offline)

      assert services[ctx.service_id].error == :invalid_dhcp_store
      silent(ctx.c4, v4(1))
      silent(ctx.c6, v6(1))

      if ctx.damage == :truncated_file,
        do: assert(File.read!(path) == "truncated"),
        else: refute(File.exists?(path))

      File.rename!(path <> ".saved", path)
      assert {:ok, _} = ServiceManager.submit_plan(offline, ctx.plan)
      assert leases(offline) == confirmed
      assert duid == acquire(ctx)
    end
  end

  test "incompatible active lease rolls the plan back and preserves both bindings", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    duid = acquire(ctx)

    changed =
      put_in(ctx.plan, ["services", Access.at(0), "config", "range_start"], "192.168.1.101")

    assert {:error, %{recovery: :ok}} = ServiceManager.submit_plan(pid, changed)
    assert %{ready: true, services: services} = ServiceManager.status(pid)
    for id <- ~w(lan4 lan6), do: assert(services[id].active.leases == 1)
    assert duid == acquire(ctx)
  end

  defp pending_request(ctx, "dhcpv4") do
    assert {:ok, %{yiaddr: {192, 168, 1, 100}}} = DHCPv4.Message.decode(exchange(ctx.c4, v4(1)))
    {ctx.c4, v4(3)}
  end

  defp pending_request(ctx, "dhcpv6") do
    assert <<2, 0, 0, 1, 2::16, 18::16, duid::binary-size(18), _::binary>> =
             exchange(ctx.c6, v6(1))

    {ctx.c6, v6(3, duid)}
  end

  for {family, id} <- [{"dhcpv4", "lan4"}, {"dhcpv6", "lan6"}] do
    @tag capture_log: true, family: family, service_id: id
    test "#{family} withholds the reply on a failed lease write and recovers with the store",
         ctx do
      pid = manager(ctx)
      assert %{ready: true, services: services} = ServiceManager.status(pid)
      runtime = services[ctx.service_id].runtime_pid
      ref = Process.monitor(runtime)
      {client, request} = pending_request(ctx, ctx.family)
      dir = Path.join(ctx.dir, ctx.family)
      File.rename!(dir, dir <> ".saved")
      File.write!(dir, "write failure")
      assert :ok = send_packet(client, request)
      assert_receive {:DOWN, ^ref, :process, ^runtime, :dhcp_commit_failed}, 5_000
      File.rm!(dir)
      File.rename!(dir <> ".saved", dir)
      assert {:error, :timeout} = :gen_udp.recv(elem(client, 0), 0, 150)

      assert %{leases: 0, offers: 0, persistence_errors: 1} =
               await_repair(pid, ctx.service_id, runtime, 100)

      acquire(ctx)
    end
  end

  test "large clock changes suspend replies without expiring the live pool", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    duid = acquire(ctx)
    runtime = ServiceManager.status(pid).services["lan6"].runtime_pid
    clock = :sys.get_state(runtime).clock
    :sys.replace_state(runtime, &%{&1 | clock: clock - 60})

    assert %{ready: false, error: :dhcp_clock_changed, leases: 1} =
             ServiceManager.status(pid).services["lan6"].active

    silent(ctx.c6, v6(1))
    :sys.replace_state(runtime, &%{&1 | clock: clock})
    assert ServiceManager.status(pid).ready
    assert duid == acquire(ctx)
  end

  test "a burst of competing clients cannot obtain the same address", ctx do
    single = put_in(ctx.plan, ["services", Access.at(0), "config", "range_end"], "192.168.1.100")
    single = put_in(single, ["services", Access.at(0), "config", "excluded"], [])
    File.write!(ctx.source, elem(ConfigSpec.encode(single), 1))
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    {sock, _, _} = ctx.c4
    <<head::binary-size(33), _, tail::binary>> = v4(1)
    for n <- 1..16, do: assert(:ok = send_packet(ctx.c4, <<head::binary, n, tail::binary>>))
    assert {:ok, {_, _, offer}} = :gen_udp.recv(sock, 0, 2_000)
    assert {:ok, %{chaddr: <<2, 3, 4, 5, 6, winner, _::binary>>}} = DHCPv4.Message.decode(offer)
    assert {:error, :timeout} = :gen_udp.recv(sock, 0, 150)
    <<request::binary-size(33), _, rest::binary>> = v4(3)

    assert {:ok, ack} =
             DHCPv4.Message.decode(exchange(ctx.c4, <<request::binary, winner, rest::binary>>))

    assert hd(ack.options).value == <<5>>
    assert %{leases: 1, offers: 0} = ServiceManager.status(pid).services["lan4"].active
  end

  test "both listeners coexist with DNS and Flow Audit across a failed rebind", ctx do
    pid = manager(ctx)
    assert ServiceManager.status(pid).ready
    {dns_port, audit_port} = YellowDog.Worker.Test.FakeDnsServer.available_ports(@v4)
    {:ok, example} = ConfigSpec.decode(File.read!("examples/flow_audit.toml"))
    services = Map.new(example["services"], &{&1["type"], &1})
    dns = put_in(services["dns"], ["config", "port"], dns_port)
    audit = put_in(services["flow_audit"], ["config", "port"], audit_port)

    plan = %{
      ctx.plan
      | "services" => ctx.plan["services"] ++ [dns, audit],
        "resources" => example["resources"]
    }

    assert {:ok, :committed} = ServiceManager.submit_plan(pid, plan)
    original = ServiceManager.status(pid).services
    duid = acquire(ctx)
    {:ok, occupied} = :gen_udp.open(0, [:inet6, ip: @v6, active: false])
    {:ok, port} = :inet.port(occupied)
    bad = put_in(plan, ["services", Access.at(1), "config", "port"], port)
    assert {:error, %{recovery: :ok}} = ServiceManager.submit_plan(pid, bad)
    :gen_udp.close(occupied)
    assert %{ready: true, services: next} = ServiceManager.status(pid)

    for id <- ~w(dns-primary audit lan4),
        do: assert(next[id].runtime_pid == original[id].runtime_pid)

    assert duid == acquire(ctx)

    wire =
      DNS.Message.new()
      |> DNS.Message.add_question(DNS.Message.Question.new("ns1.example.com.", 1, 1))
      |> DNS.to_iodata()

    assert {:ok, reply} = Abyss.Client.send_recv(@v4, dns_port, wire, 1_000, source: @v4)
    assert [%{data: %{data: {192, 0, 2, 53}}}] = DNS.Message.from_iodata(reply).anlist
  end

  defp await_repair(_, _, _, 0), do: flunk("DHCP listener was not repaired")

  defp await_repair(pid, id, previous, attempts) do
    case ServiceManager.status(pid) do
      %{ready: true, services: %{^id => %{runtime_pid: next, active: active}}}
      when next != previous ->
        active

      _ ->
        Process.sleep(50)
        await_repair(pid, id, previous, attempts - 1)
    end
  end
end
