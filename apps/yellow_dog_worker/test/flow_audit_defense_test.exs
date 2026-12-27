defmodule YellowDog.Worker.FlowAudit.DefenseTest do
  use ExUnit.Case, async: false

  alias YellowDog.{ConfigSpec, Worker}
  alias YellowDog.Worker.ServiceManager

  @moduletag :tmp_dir
  @dns_id "cccccccc-aaaa-4000-8000-000000000001"
  @alias_id "cccccccc-aaaa-4000-8000-000000000002"

  setup %{tmp_dir: dir} do
    {:ok, plan} = ConfigSpec.decode(File.read!("examples/flow_audit.toml"))
    dns = Enum.find(plan["services"], &(&1["type"] == "dns"))
    audit = Enum.find(plan["services"], &(&1["type"] == "flow_audit"))
    [dns_port, audit_port] = ports()
    dns = put_in(dns, ["config", "port"], dns_port)

    audit =
      update_in(
        audit,
        ["config"],
        &Map.merge(&1, %{"port" => audit_port, "response_mode" => "both"})
      )

    plan = %{plan | "services" => [dns, audit]}
    manager = start_manager(dir, plan)
    assert {:ok, _} = Worker.submit_plan(plan, manager)
    %{plan: plan, manager: manager, table: :sys.get_state(manager).audit_table}
  end

  test "invalid replacements never drop a live rule and a fresh empty set revokes it", ctx do
    rule = rule("dns")
    apply_dns(ctx, rule)
    revoke = batch(ctx.plan, [])

    for invalid <- [
          %{revoke | "revision" => 2},
          %{revoke | "worker_id" => "other"},
          %{revoke | "issued_at_ms" => revoke["issued_at_ms"] - 61_000},
          %{revoke | "rules" => [%{rule | "target" => "*.test"}]}
        ] do
      assert :invalid = ServiceManager.sync_policies(ctx.manager, invalid, self())
      assert :ets.member(ctx.table, :sinkholes)
    end

    assert %{"states" => states, "clean" => true} = sync(ctx.manager, revoke)
    assert states == %{}
    refute :ets.member(ctx.table, :sinkholes)
  end

  test "local expiry runs without a management connection", ctx do
    apply_dns(ctx, rule("dns", 750))
    assert eventually(fn -> not :ets.member(ctx.table, :sinkholes) end)
  end

  test "a response process crash clears its projection without losing DNS", ctx do
    original = Worker.status(ctx.manager).services["dns-primary"].runtime_pid
    apply_dns(ctx, rule("dns"))
    Process.exit(:sys.get_state(ctx.manager).defense, :kill)
    assert eventually(fn -> not :ets.member(ctx.table, :sinkholes) end)
    assert Worker.status(ctx.manager).services["dns-primary"].runtime_pid == original
    apply_dns(ctx, rule("dns"))
  end

  test "publishing a disabled revision clears live state without restarting DNS", ctx do
    original = Worker.status(ctx.manager).services["dns-primary"].runtime_pid
    rule = rule("dns")
    apply_dns(ctx, rule)
    plan = put_in(ctx.plan, ["services", Access.at(1), "config", "response_mode"], "disabled")
    plan = %{plan | "revision" => 2}
    assert {:ok, _} = Worker.submit_plan(plan, ctx.manager)
    refute :ets.member(ctx.table, :sinkholes)
    assert Worker.status(ctx.manager).services["dns-primary"].runtime_pid == original

    for scope <- [ctx.plan, plan] do
      assert :invalid = ServiceManager.sync_policies(ctx.manager, batch(scope, [rule]), self())
    end

    refute :ets.member(ctx.table, :sinkholes)
  end

  test "missing firewall credentials fail only the alias action", ctx do
    desired = batch(ctx.plan, [rule("dns"), rule("alias")])
    nonce = desired["nonce"]
    owner = self()

    assert %{"states" => %{@dns_id => "applied", @alias_id => "pending"}} =
             sync(ctx.manager, desired)

    assert_receive {:flow_policy_status, ^owner,
                    %{
                      "nonce" => ^nonce,
                      "states" => %{@dns_id => "applied", @alias_id => "failed"}
                    }},
                   2_000

    assert :ets.member(ctx.table, :sinkholes)
    refute File.exists?(Path.join(ctx.tmp_dir, "flow-audit-alias-state.json"))
  end

  test "recovery never replays a sinkhole or acknowledges cleanup with an unreadable journal",
       ctx do
    apply_dns(ctx, rule("dns"))
    stop_supervised!(ServiceManager)
    journal = Path.join(ctx.tmp_dir, "flow-audit-alias-state.json")
    File.write!(journal, "{}")
    File.chmod!(journal, 0o600)

    restored = start_manager(ctx.tmp_dir, ctx.plan)
    assert Worker.status(restored).origin == :snapshot
    state = :sys.get_state(restored)
    assert is_pid(state.defense)
    refute :ets.member(state.audit_table, :sinkholes)
    assert eventually(fn -> is_nil(:sys.get_state(state.defense).task) end)
    assert %{"clean" => false} = sync(restored, batch(ctx.plan, []))
    assert File.read!(journal) == "{}"
  end

  defp apply_dns(ctx, rule) do
    assert %{"states" => %{@dns_id => "applied"}} = sync(ctx.manager, batch(ctx.plan, [rule]))

    assert :ets.lookup(ctx.table, :sinkholes) == [
             {:sinkholes, %{"cached.test" => rule["expires_at_ms"]}}
           ]
  end

  defp sync(manager, %{"nonce" => nonce} = batch) do
    owner = self()
    assert :ok = ServiceManager.sync_policies(manager, batch, owner)
    assert_receive {:flow_policy_status, ^owner, %{"nonce" => ^nonce} = receipt}, 2_000
    receipt
  end

  defp batch(plan, rules) do
    %{
      "worker_id" => plan["worker_id"],
      "revision" => plan["revision"],
      "nonce" =>
        "aaaaaaaa-bbbb-4000-8000-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      "issued_at_ms" => System.system_time(:millisecond),
      "rules" => rules
    }
  end

  defp rule(kind, ttl \\ 300_000) do
    {id, target} =
      if kind == "dns", do: {@dns_id, "cached.test"}, else: {@alias_id, "203.0.113.1"}

    %{
      "id" => id,
      "kind" => kind,
      "target" => target,
      "expires_at_ms" => System.system_time(:millisecond) + ttl
    }
  end

  defp start_manager(dir, plan) do
    start_supervised!({ServiceManager, worker_id: plan["worker_id"], source: nil, data_dir: dir})
  end

  defp ports do
    sockets =
      for _ <- 1..2 do
        {:ok, socket} = :gen_udp.open(0, ip: {127, 0, 0, 1}, active: false)
        socket
      end

    for socket <- sockets do
      {:ok, port} = :inet.port(socket)
      :gen_udp.close(socket)
      port
    end
  end

  defp eventually(fun, left \\ 150)
  defp eventually(_, 0), do: false

  defp eventually(fun, left) do
    if fun.() do
      true
    else
      Process.sleep(20)
      eventually(fun, left - 1)
    end
  end
end
