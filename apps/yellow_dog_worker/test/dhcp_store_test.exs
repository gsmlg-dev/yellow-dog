defmodule YellowDog.Worker.Dhcp.StoreTest do
  use ExUnit.Case,
    async: true,
    parameterize: [%{family: "dhcpv4"}, %{family: "dhcpv6"}]

  alias YellowDog.Worker.Dhcp.{Pool, Store}

  @v4 %{
    "server_id" => "192.0.2.1",
    "subnet" => "192.0.2.0/24",
    "range_start" => "192.0.2.10",
    "range_end" => "192.0.2.15",
    "lease_time" => 3600
  }
  @v6 %{
    "server_id" => "fd00::1",
    "subnet" => "fd00::/64",
    "range_start" => "fd00::10",
    "range_end" => "fd00::15",
    "lease_time" => 3600,
    "preferred_lifetime" => 1800
  }

  setup %{family: family} do
    root = Path.join(System.tmp_dir!(), "dhcp-store-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    {config, mode, xid} =
      case family do
        "dhcpv4" -> {@v4, :select, 123}
        "dhcpv6" -> {@v6, :request, <<123::24>>}
      end

    assert {:ok, path, initial} = Store.open(root, family, config, 100)
    %{root: root, config: config, path: path, initial: initial, mode: mode, xid: xid}
  end

  defp key("dhcpv4", n), do: {<<255, 0, n>>, <<2, 0, 0, 0, 0, n>>}
  defp key("dhcpv6", n), do: {<<4::16, 42::128>>, n}

  defp bind(ctx, state, n) do
    key = key(ctx.family, n)
    assert {:ok, offered, ip} = Pool.offer(state, ctx.config, key, nil, ctx.xid, 100)
    assert {:ok, bound, ^ip} = Pool.bind(offered, ctx.config, key, ip, ctx.xid, ctx.mode, 100)
    {bound, ip}
  end

  test "identity is durable from first startup and tentative offers never enter the snapshot",
       ctx do
    case ctx.family do
      "dhcpv4" -> assert ctx.initial.duid == nil
      "dhcpv6" -> assert <<4::16, _::48, 4::4, _::12, 2::2, _::62>> = ctx.initial.duid
    end

    assert Bitwise.band(File.stat!(ctx.path).mode, 0o777) == 0o600
    before_offer = File.read!(ctx.path)

    assert {:ok, offered, _} =
             Pool.offer(ctx.initial, ctx.config, key(ctx.family, 1), nil, ctx.xid, 100)

    assert :ok = Store.commit(ctx.path, ctx.initial, offered, 100)
    assert File.read!(ctx.path) == before_offer
    assert Store.open(ctx.root, ctx.family, ctx.config, 101) == {:ok, ctx.path, ctx.initial}
  end

  test "recovery refuses an earlier clock than the last durable grant", ctx do
    {active, _} = bind(ctx, ctx.initial, 1)
    assert :ok = Store.commit(ctx.path, ctx.initial, active, 100)
    assert {:error, :dhcp_clock_rollback} = Store.open(ctx.root, ctx.family, ctx.config, 99)
    assert {:ok, _, ^active} = Store.open(ctx.root, ctx.family, ctx.config, 100)
  end

  test "recovery keeps absolute expiries, quarantine and transaction identity", ctx do
    {active, first} = bind(ctx, ctx.initial, 1)
    {two, second} = bind(ctx, active, 2)
    declined = Pool.decline(two, key(ctx.family, 2), second, 101)

    assert {:ok, pending, third} =
             Pool.offer(declined, ctx.config, key(ctx.family, 3), nil, ctx.xid, 102)

    assert third not in [first, second]
    assert :ok = Store.commit(ctx.path, ctx.initial, pending, 102)

    assert {:ok, _, recovered} = Store.open(ctx.root, ctx.family, ctx.config, 110)
    assert recovered == declined
    assert recovered.leases[first].until == 3700
    assert recovered.declined == %{second => 701}

    assert {:ok, ^recovered, ^first} =
             Pool.bind(recovered, ctx.config, key(ctx.family, 1), first, ctx.xid, ctx.mode, 110)

    assert {:ok, _, ^active} = Store.open(ctx.root, ctx.family, ctx.config, 701)
    assert Store.open(ctx.root, ctx.family, ctx.config, 3700) == {:ok, ctx.path, ctx.initial}
  end

  test "an incompatible pool fails closed without erasing bindings and becomes valid after expiry",
       ctx do
    {active, _} = bind(ctx, ctx.initial, 1)
    assert :ok = Store.commit(ctx.path, ctx.initial, active, 100)
    updated = Map.put(ctx.config, "excluded", [ctx.config["range_start"]])
    assert {:error, :incompatible_dhcp_pool} = Store.open(ctx.root, ctx.family, updated, 110)
    assert {:ok, _, ^active} = Store.open(ctx.root, ctx.family, ctx.config, 120)
    assert Store.open(ctx.root, ctx.family, updated, 3700) == {:ok, ctx.path, ctx.initial}
  end

  test "a committed release survives a configuration rollback", ctx do
    {active, ip} = bind(ctx, ctx.initial, 1)
    assert :ok = Store.commit(ctx.path, ctx.initial, active, 100)
    updated = Map.put(ctx.config, "lease_time", 7200)
    assert {:ok, _, ^active} = Store.open(ctx.root, ctx.family, updated, 110)
    released = Pool.release(active, key(ctx.family, 1), ip, 111)
    assert :ok = Store.commit(ctx.path, active, released, 111)
    assert Store.open(ctx.root, ctx.family, ctx.config, 112) == {:ok, ctx.path, ctx.initial}
  end

  test "corrupt, truncated and missing snapshots never initialize a fresh pool", ctx do
    {active, _} = bind(ctx, ctx.initial, 1)
    assert :ok = Store.commit(ctx.path, ctx.initial, active, 100)
    bytes = File.read!(ctx.path)
    prefix_size = byte_size(bytes) - 1
    <<prefix::binary-size(prefix_size), last>> = bytes

    for invalid <- [<<>>, prefix, <<prefix::binary, Bitwise.bxor(last, 1)>>] do
      File.write!(ctx.path, invalid)
      assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 110)
      assert File.read!(ctx.path) == invalid
    end

    File.rm!(ctx.path)
    assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 110)
    refute File.exists?(ctx.path)
  end

  test "a damaged or symlinked marker is rejected and only valid snapshots are adopted", ctx do
    marker = Path.join(ctx.root, ctx.family <> ".initialized")
    assert Bitwise.band(File.stat!(marker).mode, 0o777) == 0o600
    File.rename!(marker, marker <> ".saved")
    File.ln_s!(marker <> ".saved", marker)
    assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 101)

    File.rm!(marker)
    File.write!(marker, "invalid")
    assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 102)
    assert File.read!(marker) == "invalid"

    File.rm!(marker)
    File.write!(ctx.path, "truncated")
    assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 103)
    refute File.exists?(marker)
  end

  test "a valid snapshot from another family or a symlink cannot substitute for local state",
       ctx do
    {other_type, config} = if ctx.family == "dhcpv4", do: {"dhcpv6", @v6}, else: {"dhcpv4", @v4}
    assert {:ok, other, _} = Store.open(ctx.root, other_type, config, 100)
    backup = ctx.path <> ".backup"
    File.rename!(ctx.path, backup)
    File.cp!(other, ctx.path)
    assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 101)
    File.rm!(ctx.path)
    File.ln_s!(backup, ctx.path)
    assert {:error, :invalid_dhcp_store} = Store.open(ctx.root, ctx.family, ctx.config, 102)
  end

  test "a failed write reports failure and leaves the last successful state recoverable", ctx do
    {active, _} = bind(ctx, ctx.initial, 1)
    assert :ok = Store.commit(ctx.path, ctx.initial, active, 100)
    {next, _} = bind(ctx, active, 2)

    # Replacing the directory with a regular file makes writes fail even as root.
    dir = Path.dirname(ctx.path)
    backup = dir <> ".backup"
    File.rename!(dir, backup)
    File.write!(dir, "blocked")
    assert {:error, :dhcp_commit_failed} = Store.commit(ctx.path, active, next, 101)
    File.rm!(dir)
    File.rename!(backup, dir)
    assert {:ok, _, ^active} = Store.open(ctx.root, ctx.family, ctx.config, 110)
  end
end
