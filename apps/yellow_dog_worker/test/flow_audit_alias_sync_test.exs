defmodule YellowDog.Worker.FlowAudit.AliasSyncTest do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.FlowAudit.{AliasSync, Defense}
  alias YellowDog.Worker.FlowAudit
  alias YellowDog.Worker.FlowAudit.Check

  @moduletag :tmp_dir
  @name "YD_Deny"
  @ip "203.0.113.77"
  @existing "2001:db8::12"
  @uuid "87654321-abcd-4000-9999-123456789012"
  @loopback {127, 0, 0, 1}

  setup %{tmp_dir: dir} do
    %{
      dir: dir,
      config: Path.join(dir, "flow-audit-alias.json"),
      journal: Path.join(dir, "flow-audit-alias-state.json")
    }
  end

  test "explicit acceptance reads the table and cross-checks absence without claiming an IP",
       ctx do
    {:ok, socket} = :gen_udp.open(0, ip: @loopback, active: false)
    {:ok, port} = :inet.port(socket)
    :gen_udp.close(socket)
    {:ok, plan} = YellowDog.ConfigSpec.decode(File.read!("examples/flow_audit.toml"))

    service =
      Enum.find(plan["services"], &(&1["type"] == "flow_audit"))
      |> put_in(["config", "port"], port)

    pid = start_supervised!({FlowAudit, [service: service, data_dir: ctx.dir]})

    probe = %{
      client: "127.0.0.1",
      peer: @ip,
      domain: "lab.example",
      port: 443,
      since_ms: System.system_time(:millisecond)
    }

    {:ok, %{alias: :not_requested}} = Check.run(pid, probe: probe)

    gateway =
      serve(
        ctx,
        open() ++
          [list([]), references(@ip, [])] ++
          open() ++
          [list([@ip])] ++
          open() ++ [list([]), references(@ip, [@name])]
      )

    for verdict <- [:absent, :present, :unknown] do
      assert {:ok, %{alias: %{peer: ^verdict, table: :readable, journal_present: false}} = report} =
               Check.run(pid, probe: probe, gateway: true)

      for private <- [@ip, @name, @uuid, "test-secret", "lab.example", ctx.dir] do
        refute Jason.encode!(report) =~ private
      end
    end

    Task.await(gateway, 10_000)
    refute File.exists?(ctx.journal)
  end

  test "no work or bad input cannot initiate any firewall write", ctx do
    refute AliasSync.pending?(ctx.dir)
    assert %{} == AliasSync.sync(ctx.dir, [])
    assert %{@ip => "failed"} == AliasSync.sync(ctx.dir, [@ip])
    assert %{} == AliasSync.sync(ctx.dir, [@ip], %{@ip => 0})

    for target <- ["127.0.0.1", "192.168.12.1", "203.0.113.0/24", "bad", "::1", nil] do
      assert :unavailable = AliasSync.sync(ctx.dir, [target])
    end

    assert :unavailable = AliasSync.sync(ctx.dir, List.duplicate(@ip, 17))
    File.write!(ctx.journal, "{}")
    File.chmod!(ctx.journal, 0o600)
    assert :unavailable = AliasSync.sync(ctx.dir, [])
    assert AliasSync.pending?(ctx.dir)
  end

  test "the alias must be enabled, external, and active", ctx do
    static = %{"name" => @name, "enabled" => "1", "type" => %{"host" => %{"selected" => 1}}}
    disabled = Map.merge(static, %{"enabled" => "0", "type" => external()})

    steps =
      ([resolve(), detail(static), resolve(), detail(disabled)] ++ open())
      |> List.replace_at(-1, active([]))

    gateway = serve(ctx, steps)

    for _ <- 1..3 do
      assert %{@ip => "failed"} == AliasSync.sync(ctx.dir, [@ip])
      refute AliasSync.pending?(ctx.dir)
    end

    Task.await(gateway, 15_000)
  end

  test "never claims a pre-existing entry, only removes its own IP and verifies changes", ctx do
    steps =
      open() ++
        [
          list([@existing <> "/128"]),
          references(@ip, []),
          change(:add, @ip),
          list([@ip <> "/32", @existing])
        ] ++
        open() ++
        [list([@existing, @ip])] ++
        open() ++
        [
          list([@existing, @ip]),
          change(:delete, @ip),
          list([@existing]),
          references(@ip, ["Other"])
        ]

    gateway = serve(ctx, steps)

    for _ <- 1..2 do
      assert %{@ip => "applied", @existing => "preexisting"} ==
               AliasSync.sync(ctx.dir, [@ip, @existing])

      assert AliasSync.pending?(ctx.dir)
      assert Bitwise.band(File.stat!(ctx.journal).mode, 0o777) == 0o600
      journal = File.read!(ctx.journal)
      assert %{"owned" => [@ip]} = Jason.decode!(journal)
      refute journal =~ "test-secret"
      refute journal =~ @existing
      refute journal =~ "127.0.0.1"
    end

    assert %{} == AliasSync.sync(ctx.dir, [])
    refute AliasSync.pending?(ctx.dir)
    Task.await(gateway, 15_000)
  end

  test "incomplete grids, networks and an ambiguous empty list cannot confer ownership", ctx do
    bad =
      {:get, "alias_util/list/#{@name}", nil,
       %{"rows" => [], "current" => 1, "rowCount" => 0, "total" => 1}}

    steps =
      open() ++
        [bad] ++
        open() ++
        [list(["203.0.113.0/24"])] ++
        open() ++ [list([]), references(@ip, [@name])]

    gateway = serve(ctx, steps)

    for _ <- 1..3 do
      assert %{@ip => "failed"} == AliasSync.sync(ctx.dir, [@ip])
      refute AliasSync.pending?(ctx.dir)
    end

    Task.await(gateway, 15_000)
  end

  test "lost replies, unreachable credentials and a replaced alias retain a cleanup obligation",
       ctx do
    new_uuid = "11111111-2222-3333-4444-555555555555"

    steps =
      open() ++
        [list([]), references(@ip, []), change(:add, @ip, :lost)] ++
        open(new_uuid) ++
        open() ++
        [list([@ip]), change(:delete, @ip), list([@ip])] ++
        open() ++
        [list([]), references(@ip, [@name])] ++
        open() ++
        [list([@ip]), change(:delete, @ip, :lost)] ++
        open() ++ [list([]), references(@ip, [])]

    gateway = serve(ctx, steps)
    assert %{@ip => "failed"} == AliasSync.sync(ctx.dir, [@ip])
    assert AliasSync.pending?(ctx.dir)
    File.chmod!(ctx.config, 0o644)
    assert %{@ip => "removing"} == AliasSync.sync(ctx.dir, [])
    File.chmod!(ctx.config, 0o600)

    for _ <- 1..4 do
      assert %{@ip => "removing"} == AliasSync.sync(ctx.dir, [])
      assert AliasSync.pending?(ctx.dir)
    end

    assert %{} == AliasSync.sync(ctx.dir, [])
    refute AliasSync.pending?(ctx.dir)
    Task.await(gateway, 15_000)
  end

  test "a successful acknowledgement without readback cannot report applied", ctx do
    gateway =
      serve(
        ctx,
        open() ++
          [list([]), references(@ip, []), change(:add, @ip), list([])] ++
          open() ++ [list([]), references(@ip, [])]
      )

    assert %{@ip => "failed"} == AliasSync.sync(ctx.dir, [@ip])
    assert AliasSync.pending?(ctx.dir)
    assert %{} == AliasSync.sync(ctx.dir, [])
    Task.await(gateway, 15_000)
  end

  test "recovery after cancellation treats an expired policy as cleanup only", ctx do
    gateway =
      serve(
        ctx,
        open() ++
          [list([]), references(@ip, []), change(:add, @ip, {:pause, self()})] ++
          open() ++ [list([@ip]), change(:delete, @ip), list([]), references(@ip, [])]
      )

    expiry = System.system_time(:millisecond) + 30_000
    task = Task.async(fn -> AliasSync.sync(ctx.dir, [@ip], %{@ip => expiry}) end)
    assert_receive :add_requested, 5000
    assert AliasSync.pending?(ctx.dir)
    assert :unavailable = AliasSync.sync(ctx.dir, [])
    Task.shutdown(task, :brutal_kill)
    send(gateway.pid, :resume)
    assert_receive :resumed, 5000
    assert %{} == AliasSync.sync(ctx.dir, [@ip], %{@ip => 0})
    refute AliasSync.pending?(ctx.dir)
    Task.await(gateway, 15_000)
  end

  test "expiry during gateway outage stays pending until a verified retry", ctx do
    gateway =
      serve(
        ctx,
        open() ++
          [list([]), references(@ip, []), change(:add, @ip), list([@ip])] ++
          [put_elem(resolve(), 3, :lost)] ++
          open() ++ [list([@ip]), change(:delete, @ip), list([]), references(@ip, [])]
      )

    table = :ets.new(:observer, [:set, :public])
    {:ok, pid} = Defense.start_link(ctx.dir, table)
    t = System.system_time(:millisecond)
    rule = %{"id" => @uuid, "kind" => "alias", "target" => @ip, "expires_at_ms" => t + 4000}
    batch = %{"issued_at_ms" => t, "nonce" => "lab", "rules" => [rule]}
    assert :ok = Defense.replace(pid, batch, {self(), self()}, true)
    assert_receive {:flow_policy_status, _, %{"states" => %{@uuid => "pending"}}}
    assert_receive {:flow_policy_status, _, %{"states" => %{@uuid => "applied"}}}, 5000
    assert AliasSync.pending?(ctx.dir)

    # No new Management batch. The local timer expires the desired rule
    # while the gateway drops the first recovery request.
    assert_receive {:flow_policy_status, _, %{"clean" => false, "states" => expired}}, 7000
    assert expired == %{}
    assert %{"owned" => [@ip]} = Jason.decode!(File.read!(ctx.journal))

    send(pid, :reconcile)
    assert_receive {:flow_policy_status, _, %{"clean" => true, "states" => restored}}, 5000
    assert restored == %{}
    refute AliasSync.pending?(ctx.dir)
    Task.await(gateway, 5000)
    GenServer.stop(pid)
  end

  test "revoke while the gateway is checking references stops the pending add", ctx do
    lookup = references(@ip, [])
    paused = put_elem(lookup, 3, {:delay, self(), elem(lookup, 3)})
    gateway = serve(ctx, open() ++ [list([]), paused])
    table = :ets.new(:observer, [:set, :public])
    {:ok, pid} = Defense.start_link(ctx.dir, table)
    t = System.system_time(:millisecond)
    rule = %{"id" => @uuid, "kind" => "alias", "target" => @ip, "expires_at_ms" => t + 60_000}
    first = %{"issued_at_ms" => t, "nonce" => "first", "rules" => [rule]}
    assert :ok = Defense.replace(pid, first, {self(), self()}, true)
    assert_receive :lookup_started, 5000
    revoked = %{"issued_at_ms" => t + 1, "nonce" => "revoked", "rules" => []}
    assert :ok = Defense.replace(pid, revoked, {self(), self()}, true)
    assert_receive {:flow_policy_status, _, %{"nonce" => "revoked", "clean" => false}}
    send(gateway.pid, :resume)
    Task.await(gateway, 5000)
    assert_receive {:flow_policy_status, _, %{"nonce" => "revoked", "clean" => true}}, 2000
    refute AliasSync.pending?(ctx.dir)
    assert :invalid = Defense.replace(pid, first, {self(), self()}, true)
    GenServer.stop(pid)
  end

  defp external, do: %{"external" => %{"selected" => 1}, "host" => %{"selected" => 0}}

  defp resolve(uuid \\ @uuid),
    do: {:get, "alias/get_alias_u_u_i_d/#{@name}", nil, %{"uuid" => uuid}}

  defp detail(alias_data, uuid \\ @uuid),
    do: {:get, "alias/get_item/#{uuid}", nil, %{"alias" => alias_data}}

  defp active(names), do: {:get, "alias_util/aliases", nil, names}

  defp open(uuid \\ @uuid) do
    [
      resolve(uuid),
      detail(%{"name" => @name, "enabled" => "1", "type" => external()}, uuid),
      active([@name])
    ]
  end

  defp list(ips) do
    rows = Enum.map(ips, &%{"ip" => &1})
    n = length(rows)

    {:get, "alias_util/list/#{@name}", nil,
     %{"current" => 1, "rowCount" => n, "total" => n, "rows" => rows}}
  end

  defp references(ip, names),
    do:
      {:post, "alias_util/find_references", %{"ip" => ip},
       %{"status" => "ok", "matches" => names}}

  defp change(op, ip, response \\ %{"status" => "done"}),
    do: {:post, "alias_util/#{op}/#{@name}", %{"address" => ip}, response}

  # A strict loopback server checks every HTTPS verb, path and body. The
  # journal must already be durable when it observes a mutating request.
  defp serve(ctx, steps) do
    extensions = [{:Extension, {2, 5, 29, 17}, false, [iPAddress: <<127, 0, 0, 1>>]}]
    opts = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    cert = :public_key.pkix_test_data(%{root: opts, peer: [extensions: extensions] ++ opts})
    ca_file = Path.join(ctx.dir, "ca.pem")
    entries = for der <- cert[:cacerts], do: {:Certificate, der, :not_encrypted}
    File.write!(ca_file, :public_key.pem_encode(entries))

    {:ok, listener} =
      :ssl.listen(0, [
        :binary,
        ip: @loopback,
        active: false,
        cert: cert[:cert],
        key: cert[:key],
        log_level: :none
      ])

    {:ok, {@loopback, port}} = :ssl.sockname(listener)

    config = %{
      url: "https://127.0.0.1:#{port}",
      key: "lab",
      secret: "test-secret",
      alias: @name,
      ca_file: ca_file
    }

    File.write!(ctx.config, Jason.encode!(config))
    File.chmod!(ctx.config, 0o600)

    Task.async(fn ->
      try do
        for {method, path, body, result} <- steps do
          {:ok, tcp} = :ssl.transport_accept(listener, 5000)
          {:ok, socket} = :ssl.handshake(tcp, 5000)
          {head, data} = read_request(socket, "")
          verb = if method == :get, do: "GET", else: "POST"
          assert String.starts_with?(head, "#{verb} /api/firewall/#{path} HTTP/1.1\r\n")
          assert head =~ "Authorization: Basic " <> Base.encode64("lab:test-secret")

          if body do
            assert Jason.decode!(data) == body
          else
            assert data == ""
          end

          if body && body["address"] do
            assert body["address"] in Jason.decode!(File.read!(ctx.journal))["owned"]
          end

          reply(socket, result)
          :ssl.close(socket)
        end
      after
        :ssl.close(listener)
      end
    end)
  end

  defp reply(_, :lost), do: :ok

  defp reply(socket, {:delay, owner, result}) do
    send(owner, :lookup_started)
    assert_receive :resume, 5000
    reply(socket, result)
  end

  defp reply(_, {:pause, owner}) do
    send(owner, :add_requested)
    assert_receive :resume, 5000
    send(owner, :resumed)
  end

  defp reply(socket, result) do
    json = Jason.encode!(result)

    :ok =
      :ssl.send(socket, [
        "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(json)}\r\n\r\n",
        json
      ])
  end

  defp read_request(socket, acc) do
    with [head, data] <- String.split(acc, "\r\n\r\n", parts: 2),
         expected =
           (case Regex.run(~r/Content-Length: (\d+)/i, head) do
              [_, n] -> String.to_integer(n)
              _ -> 0
            end),
         true <- expected == byte_size(data) do
      {head, data}
    else
      _ ->
        {:ok, part} = :ssl.recv(socket, 0, 5000)
        read_request(socket, acc <> part)
    end
  end
end
