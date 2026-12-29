defmodule YellowDog.Worker.Dhcp.IdentitiesTest do
  use ExUnit.Case,
    async: false,
    parameterize: [
      %{
        type: "dhcpv4",
        ip: {192, 0, 2, 7},
        peer: {203, 0, 113, 9},
        key: {"opaque-client", <<2, 1, 2, 3, 4, 5>>},
        other: {"another-client", <<2, 1, 2, 3, 4, 5>>}
      },
      %{
        type: "dhcpv6",
        ip: {0x2001, 0xDB8, 1, 0, 0, 0, 0, 7},
        peer: {0x2001, 0xDB8, 2, 0, 0, 0, 0, 9},
        key: {"opaque-duid", 42},
        other: {"opaque-duid", 43}
      }
    ]

  import YellowDog.Worker.Test.DnsLogHelpers
  alias YellowDog.Worker.Dhcp.Identities
  alias YellowDog.Worker.Dns.{Log, Resolver}
  alias YellowDog.Worker.FlowAudit
  alias YellowDog.Worker.FlowAudit.{Check, Window}
  alias YellowDog.Worker.Test.FakeDnsServer

  @now 1_800_000_000_000
  @networks ["192.0.2.0/24", "2001:db8:1::/64"]

  setup ctx do
    audit = :ets.new(:audit, [:public])
    gate = :ets.new(:dhcp_gate, [:protected])
    service = %{"type" => ctx.type, audit_table: audit, dhcp_gate: gate}
    %{table: audit, gate: gate, service: service, clock: :erlang.time_offset(:second)}
  end

  defp leases(ctx, key, time \\ @now), do: %{ctx.ip => %{key: key, until: div(time, 1_000) + 120}}

  test "only an authorized, live instance with a trusted clock can supply identities", ctx do
    rows = leases(ctx, ctx.key)
    Identities.attach(ctx.service, rows, ctx.clock, @now)
    refute Identities.lookup(ctx.table, ctx.ip, @now)
    :ets.insert(ctx.gate, {self(), true})
    label = Identities.lookup(ctx.table, ctx.ip, @now)
    assert label =~ ~r/^dhcp-[a-f0-9]{16}$/
    assert {sources, @now} = Identities.sources(ctx.table)
    assert {:lease, ^label} = Identities.scope(sources, ctx.ip, @now)
    :ets.delete(ctx.gate, self())
    refute Identities.lookup(ctx.table, ctx.ip, @now)
    refute match?({:lease, _}, Identities.scope(sources, ctx.ip, @now))

    :ets.insert(ctx.gate, {self(), true})
    Identities.attach(ctx.service, rows, ctx.clock + 60, @now)
    refute Identities.lookup(ctx.table, ctx.ip, @now)
    Identities.attach(ctx.service, rows, ctx.clock, @now + 10)
    assert other = Identities.lookup(ctx.table, ctx.ip, @now + 10)
    refute other == label
    refute Identities.lookup(ctx.table, ctx.ip, @now + 9)

    task = Task.async(fn -> Identities.attach(ctx.service, rows, ctx.clock, @now) end)
    :ets.insert(ctx.gate, {task.pid, true})
    Task.await(task)
    refute Identities.lookup(ctx.table, ctx.ip, @now)
    :ets.delete(ctx.table)
    refute Identities.lookup(ctx.table, ctx.ip, @now)
  end

  test "renewal, early release and expiry use half-open event-time intervals", ctx do
    :ets.insert(ctx.gate, {self(), true})
    initial = leases(ctx, ctx.key)
    writer = Identities.attach(ctx.service, initial, ctx.clock, @now)
    label = Identities.lookup(ctx.table, ctx.ip, @now)
    assert label
    refute Identities.lookup(ctx.table, ctx.ip, @now + 120_000)
    renewed = leases(ctx, ctx.key, @now + 90_000)
    :ok = Identities.commit(writer, initial, renewed, @now + 90_000)
    assert label == Identities.lookup(ctx.table, ctx.ip, @now)
    assert label == Identities.lookup(ctx.table, ctx.ip, @now + 120_000)
    :ok = Identities.commit(writer, renewed, %{}, @now + 130_000)
    assert label == Identities.lookup(ctx.table, ctx.ip, @now + 129_999)
    refute Identities.lookup(ctx.table, ctx.ip, @now + 130_000)
  end

  test "high churn retires old evidence without joining it to a later gap", ctx do
    :ets.insert(ctx.gate, {self(), true})
    writer = Identities.attach(ctx.service, %{}, ctx.clock, @now)

    for step <- 0..9 do
      at = @now + step * 2_000
      rows = leases(ctx, ctx.key, at)
      :ok = Identities.commit(writer, %{}, rows, at)
      :ok = Identities.commit(writer, rows, %{}, at + 1_000)
    end

    {sources, _} = Identities.sources(ctx.table)
    assert {:retired, _, _} = Identities.scope(sources, ctx.ip, @now)
    assert {:lease, _} = Identities.scope(sources, ctx.ip, @now + 18_000)
    assert {:ip, _, _} = Identities.scope(sources, ctx.ip, @now + 19_000)

    refute Identities.scope(sources, ctx.ip, @now + 17_000) ==
             Identities.scope(sources, ctx.ip, @now + 19_000)
  end

  test "delayed exports keep each client's DNS evidence isolated when an IP changes hands", ctx do
    :ets.insert(ctx.gate, {self(), true})
    first = leases(ctx, ctx.key)
    writer = Identities.attach(ctx.service, first, ctx.clock, @now)
    before = Identities.lookup(ctx.table, ctx.ip, @now)
    :ok = Identities.commit(writer, first, leases(ctx, ctx.other), @now + 3_000)
    replacement = Identities.lookup(ctx.table, ctx.ip, @now + 3_000)
    refute before == replacement
    {sources, _} = Identities.sources(ctx.table)
    window = Window.new(%{"networks" => @networks}, @now)

    records =
      for delta <- [2_000, 5_000] do
        %{
          src_ip: ctx.ip,
          dst_ip: ctx.peer,
          bytes: 100,
          started_at_ms: @now + delta,
          ended_at_ms: @now + delta,
          exported_at_ms: @now + 6_000
        }
      end

    window =
      %{window | native: sources}
      |> Window.observe(ctx.ip, "old.test", [{ctx.peer, 120}], @now + 1_000)
      |> Window.observe(ctx.ip, "new.test", [{ctx.peer, 120}], @now + 4_000)
      |> Window.ingest(records, @now + 6_000)

    assert [
             %{"identity" => "lease", "device" => ^replacement, "domains" => ["new.test"]},
             %{"identity" => "lease", "device" => ^before, "domains" => ["old.test"]}
           ] = Window.snapshot(window, @now + 6_000).rows

    static = %{window | devices: %{ctx.ip => "known"}}

    assert [%{"identity" => "static", "device" => "known"}] =
             Window.snapshot(static, @now + 6_000).rows
  end

  test "DNS diagnostics snapshot the pseudonym only when sampled with client disclosure", ctx do
    now = System.system_time(:millisecond)
    :ets.insert(ctx.gate, {self(), true})
    rows = leases(ctx, ctx.key, now)
    writer = Identities.attach(ctx.service, rows, ctx.clock, now)
    label = Identities.lookup(ctx.table, ctx.ip, now)
    assert label
    id = "dns-lease-#{System.unique_integer([:positive])}"
    dns = %{"config" => %{}, "id" => id, audit_table: ctx.table}
    {:ok, context} = Resolver.build_context(dns, [], nil, root_hints: [])

    packet =
      DNS.Message.new()
      |> DNS.Message.add_question(DNS.Message.Question.new("private.test.", 1, 1))
      |> DNS.to_iodata()

    enable_dns_log(%{reveal_clients: false})
    {_, masked} = Resolver.prepare(packet, context, :udp, ctx.ip)
    Log.finish(masked, :handed_off)
    enable_dns_log(%{sample_rate: 0})
    {_, skipped} = Resolver.prepare(packet, context, :udp, ctx.ip)
    Log.finish(skipped, :handed_off)

    enable_dns_log()
    {_, trace} = Resolver.prepare(packet, context, :udp, ctx.ip)
    :ok = Identities.commit(writer, rows, %{})
    Log.finish(trace, :handed_off)

    assert [query, response, summary, %{dhcp_client: ^label}, %{dhcp_client: ^label}] =
             events = await_dns_events(&(&1[:service_id] == id), 5)

    for event <- [query, response, summary], do: refute(Map.has_key?(event, :dhcp_client))
    refute :erlang.term_to_binary(events) =~ elem(ctx.key, 0)
  end

  test "native snapshots and acceptance probes follow the same live gate", ctx do
    {_, port} = FakeDnsServer.available_ports({127, 0, 0, 1})

    config = %{
      "listen_address" => "127.0.0.1",
      "exporter" => "127.0.0.1",
      "port" => port,
      "networks" => @networks,
      "lease_source" => "native"
    }

    service = %{"config" => config, "id" => "audit", audit_table: ctx.table}
    audit = start_supervised!({FlowAudit, service: service})
    assert %{"lease_status" => "unavailable"} = FlowAudit.snapshot(audit)
    Identities.attach(ctx.service, %{}, ctx.clock)
    :ets.insert(ctx.gate, {self(), true})
    assert {:ok, %{lease_source: "native", leases: :ready}} = Check.run(audit, [])
    assert %{"lease_status" => "ready"} = FlowAudit.snapshot(audit)
    :ets.delete(ctx.gate, self())
    assert {:ok, %{leases: :unavailable}} = Check.run(audit, [])
    assert %{"lease_status" => "unavailable"} = FlowAudit.snapshot(audit)
  end
end
