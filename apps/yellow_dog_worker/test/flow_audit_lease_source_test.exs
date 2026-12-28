defmodule YellowDog.Worker.FlowAudit.LeaseSourceTest do
  use ExUnit.Case, async: true
  alias YellowDog.Worker.FlowAudit.{LeaseSource, Leases, Window}

  @moduletag :tmp_dir
  @now 1_800_000_000_000
  @mac "02:00:00:10:20:30"
  @ip {192, 0, 2, 7}
  @client6 {0x2001, 0xDB8, 0, 0, 0, 0, 0, 7}

  setup %{tmp_dir: dir} do
    conf = %{"lease_source" => "local", "networks" => ["192.0.2.0/24", "2001:db8::/64"]}
    source = LeaseSource.new(conf, dir)

    %{
      window: Window.new(conf, @now - 90_000),
      source: source,
      lease_path: Path.join(dir, "flow-audit-leases.json")
    }
  end

  defp lease do
    %{
      "ip" => "192.0.2.7",
      "mac" => @mac,
      "starts_at_ms" => @now - 60_000,
      "expires_at_ms" => @now + 5_000
    }
  end

  defp response(rows), do: %{"result" => 0, "arguments" => %{"leases" => rows}}

  test "local leases are opt-in and the path is fixed", ctx do
    File.write!(ctx.lease_path, Jason.encode!([lease()]))
    off = LeaseSource.new(%{}, ctx.tmp_dir)
    assert {%{status: :disabled}, window} = LeaseSource.refresh(off, ctx.window, @now)
    assert :unknown = Leases.lookup(window.leases, @ip, @now)
  end

  test "API refresh is atomic, never reads the local snapshot, and resets coverage on failure",
       ctx do
    File.write!(ctx.lease_path, Jason.encode!([lease()]))
    conf = %{"lease_source" => "opnsense", "networks" => ["192.0.2.0/24"]}
    assert %{status: :unavailable} = LeaseSource.new(conf, nil)
    source = LeaseSource.new(conf, ctx.tmp_dir)
    assert {^source, original} = LeaseSource.refresh(source, ctx.window, @now)
    assert :unknown = Leases.lookup(original.leases, @ip, @now)
    rows = {:ok, [lease()]}

    assert {%{status: :ready, ready_since: @now} = online, w} =
             LeaseSource.complete(source, original, @now, rows)

    assert {:ok, id} = Leases.lookup(w.leases, @ip, @now)
    assert {^online, ^w} = LeaseSource.complete(online, w, @now + 10, rows)

    assert {%{status: :invalid, ready_since: nil}, ^w} =
             LeaseSource.complete(online, w, @now + 20, {:ok, [lease(), lease()]})

    assert {%{status: :unavailable, ready_since: nil} = offline, ^w} =
             LeaseSource.complete(online, w, @now + 30, :unavailable)

    resumed = @now + 40

    assert {%{status: :ready, ready_since: ^resumed}, ^w} =
             LeaseSource.complete(offline, w, resumed, rows)

    assert {:ok, ^id} = Leases.lookup(w.leases, @ip, resumed)
    assert :unknown = Leases.lookup(w.leases, @ip, @now + 5_000)
    refute inspect({online, w}) =~ @mac
  end

  test "accepts full Kea replies and joins lease4 and lease6 without exposing the MAC", ctx do
    ipv4 = %{
      "ip-address" => "192.0.2.7",
      "hw-address" => @mac,
      "cltt" => div(@now, 1000) - 1,
      "valid-lft" => 61,
      "state" => 0
    }

    ipv6 =
      Map.merge(ipv4, %{"ip-address" => "2001:db8::7", "type" => "IA_NA", "duid" => "ignored"})

    delegated = Map.put(ipv6, "type", "IA_PD")
    no_mac = Map.delete(ipv6, "hw-address")

    File.write!(
      ctx.lease_path,
      Jason.encode!([
        response([ipv4, %{ipv4 | "state" => 1}]),
        response([ipv6, delegated, no_mac])
      ])
    )

    assert {%{status: :ready} = source, w} = LeaseSource.refresh(ctx.source, ctx.window, @now)
    assert {:ok, id} = Leases.lookup(w.leases, @ip, @now)
    assert {:ok, ^id} = Leases.lookup(w.leases, @client6, @now)
    assert :unknown = Leases.lookup(w.leases, @client6, @now + 60_000)
    refute inspect({source, w}) =~ @mac
    assert {^source, ^w} = LeaseSource.refresh(source, w, @now + 30_000)
  end

  test "missing, torn and failed snapshots keep previous bindings only to their expiry", ctx do
    assert {%{status: :unavailable}, _} = LeaseSource.refresh(ctx.source, ctx.window, @now - 1)
    File.write!(ctx.lease_path, Jason.encode!([lease()]))
    assert {%{status: :ready} = source, w} = LeaseSource.refresh(ctx.source, ctx.window, @now)

    for bad <- [
          "",
          "{",
          :binary.copy(" ", 524_289),
          Jason.encode!([lease(), lease()]),
          Jason.encode!(%{"result" => 1, "text" => "error"}),
          Jason.encode!(%{"result" => 0, "arguments" => %{"leases" => [], "count" => 0}}),
          Jason.encode!([response([]), %{"result" => 1}]),
          Jason.encode!(%{"result" => 3, "arguments" => %{"leases" => [], "count" => 0}}),
          Jason.encode!(%{"result" => 0, "arguments" => %{"leases" => [%{"state" => 0}]}})
        ] do
      File.write!(ctx.lease_path, bad)
      assert {%{status: :invalid}, ^w} = LeaseSource.refresh(source, w, @now + 1000)
    end

    File.rm!(ctx.lease_path)
    assert {%{status: :unavailable}, ^w} = LeaseSource.refresh(source, w, @now + 2_000)
    assert {:ok, _} = Leases.lookup(w.leases, @ip, @now + 4_999)
    assert :unknown = Leases.lookup(w.leases, @ip, @now + 5_000)
    File.write!(ctx.lease_path, "[]")
    assert {%{status: :ready}, empty} = LeaseSource.refresh(source, w, @now + 3_000)
    assert :unknown = Leases.lookup(empty.leases, @ip, @now + 3_000)
  end

  test "ignores links and directories", ctx do
    tmp = Path.join(ctx.tmp_dir, "different.json")
    File.write!(tmp, Jason.encode!([lease()]))
    File.ln_s!(tmp, ctx.lease_path)
    assert {%{status: :invalid}, _} = LeaseSource.refresh(ctx.source, ctx.window, @now)
    File.rm!(ctx.lease_path)
    File.mkdir!(ctx.lease_path)
    assert {%{status: :invalid}, _} = LeaseSource.refresh(ctx.source, ctx.window, @now)
  end
end
