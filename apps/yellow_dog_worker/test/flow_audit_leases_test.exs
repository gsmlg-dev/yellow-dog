defmodule YellowDog.Worker.FlowAudit.LeasesTest do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.Dns.Acl
  alias YellowDog.Worker.FlowAudit.Leases

  @now 1_800_000_000_000
  @client {192, 0, 2, 2}
  @client6 {0xFD00, 0, 0, 0, 0, 0, 0, 10}
  @mac "02:11:22:ab:cd:ef"
  @other "02:11:22:ab:cd:11"

  setup do
    {:ok, local} = Acl.compile(["192.0.2.0/24", "fd00::/64"])
    %{local: local, state: Leases.new()}
  end

  defp row(changes \\ %{}) do
    Map.merge(
      %{
        "ip" => "192.0.2.2",
        "mac" => @mac,
        "starts_at_ms" => @now - 5_000,
        "expires_at_ms" => @now + 60_000
      },
      changes
    )
  end

  test "half-open intervals, canonical dual-stack aliases and collector-private labels", ctx do
    rows = [row(), row(%{"ip" => "FD00::A", "mac" => String.upcase(@mac)})]
    {:ok, leases} = Leases.replace(ctx.state, rows, ctx.local, @now)
    assert :unknown = Leases.lookup(leases, @client, @now - 5_001)
    assert {:ok, id} = Leases.lookup(leases, @client, @now - 5_000)
    assert id =~ ~r/\Adhcp-[0-9a-f]{16}\z/
    assert {:ok, ^id} = Leases.lookup(leases, @client6, @now + 59_999)
    assert :unknown = Leases.lookup(leases, @client6, @now + 60_000)
    assert {:ok, ^leases} = Leases.replace(leases, Enum.reverse(rows), ctx.local, @now)
    assert {:ok, ^leases} = Leases.replace(ctx.state, rows, ctx.local, @now)

    {:ok, other} = Leases.replace(Leases.new(), rows, ctx.local, @now)
    refute Leases.lookup(other, @client, @now) == {:ok, id}
    refute inspect(leases) =~ id
    refute inspect(leases) =~ "key"
    refute :erlang.term_to_binary(leases) =~ @mac
    refute :erlang.term_to_binary(leases) =~ Base.decode16!("021122ABCDEF")
  end

  test "recycling closes the old interval at the new start even for delayed exports", ctx do
    {:ok, before} = Leases.replace(ctx.state, [row()], ctx.local, @now)
    {:ok, id} = Leases.lookup(before, @client, @now)
    next = row(%{"starts_at_ms" => @now + 1_200, "mac" => @other})
    {:ok, after_change} = Leases.replace(before, [next], ctx.local, @now + 2_000)

    assert {:ok, ^id} = Leases.lookup(after_change, @client, @now + 1_199)
    assert {:ok, replacement} = Leases.lookup(after_change, @client, @now + 1_200)
    refute replacement == id

    assert {:error, :invalid_leases} =
             Leases.replace(after_change, [row()], ctx.local, @now + 3_000)

    assert {:ok, ^replacement} = Leases.lookup(after_change, @client, @now + 3_000)
  end

  test "renewals extend coverage without rewriting a prior binding or bridging gaps", ctx do
    {:ok, state} = Leases.replace(ctx.state, [row()], ctx.local, @now)
    renewed = row(%{"starts_at_ms" => @now - 5, "expires_at_ms" => @now + 90_000})
    {:ok, state} = Leases.replace(state, [renewed], ctx.local, @now + 10)
    assert {:ok, id} = Leases.lookup(state, @client, @now - 5_000)
    assert {:ok, ^id} = Leases.lookup(state, @client, @now + 60_000)

    for invalid <- [
          row(),
          row(%{"starts_at_ms" => @now - 5_001}),
          row(%{"starts_at_ms" => @now, "mac" => @other})
        ] do
      assert {:error, :invalid_leases} = Leases.replace(state, [invalid], ctx.local, @now + 20)
    end

    later = row(%{"starts_at_ms" => @now + 95_000, "expires_at_ms" => @now + 120_000})
    {:ok, state} = Leases.replace(state, [later], ctx.local, @now + 100_000)
    assert :unknown = Leases.lookup(state, @client, @now + 90_000)
    assert {:ok, ^id} = Leases.lookup(state, @client, @now + 95_000)
  end

  test "omission closes a binding and prevents resurrection by replaying the old file", ctx do
    {:ok, before} = Leases.replace(ctx.state, [row()], ctx.local, @now)
    {:ok, state} = Leases.replace(before, [], ctx.local, @now + 1_000)
    assert {:ok, _} = Leases.lookup(state, @client, @now + 999)
    assert :unknown = Leases.lookup(state, @client, @now + 1_000)
    assert {:error, :invalid_leases} = Leases.replace(state, [row()], ctx.local, @now + 2_000)
    assert {:error, :invalid_leases} = Leases.replace(state, [row()], ctx.local, @now)
    assert {:error, :invalid_leases} = Leases.replace(before, [], ctx.local, @now)
    assert Leases.prune(state, @now) == state

    next = row(%{"starts_at_ms" => @now + 2_000, "mac" => @other})
    {:ok, state} = Leases.replace(state, [next], ctx.local, @now + 2_000)
    assert :unknown = Leases.lookup(state, @client, @now + 1_999)
    assert {:ok, _} = Leases.lookup(state, @client, @now + 2_000)
  end

  test "a valid expired row does not discard an unrelated current assignment", ctx do
    ended = row(%{"expires_at_ms" => @now})
    active = row(%{"ip" => "fd00::a"})
    {:ok, state} = Leases.replace(ctx.state, [ended, active], ctx.local, @now)
    assert :unknown = Leases.lookup(state, @client, @now)
    assert {:ok, _} = Leases.lookup(state, @client6, @now)

    assert {:error, :invalid_leases} =
             Leases.replace(ctx.state, [%{ended | "mac" => "bogus"}, active], ctx.local, @now)
  end

  test "fallback DNS scope changes across leases and stays isolated after history expires", ctx do
    initial_scope = Leases.scope(ctx.state, @client, @now - 10_000)
    {:ok, state} = Leases.replace(ctx.state, [row()], ctx.local, @now)
    last = @now + 60_000
    post_scope = Leases.scope(state, @client, last)
    refute initial_scope == post_scope
    refute post_scope == Leases.scope(state, @client6, last)
    assert Leases.scope(state, @client, @now - 10_000) == initial_scope

    old = Leases.prune(state, last + 40 * 60_000)
    assert {:ok, _} = Leases.lookup(old, @client, @now)

    retired = Leases.prune(old, last + 40 * 60_000 + 1)
    assert :unknown = Leases.lookup(retired, @client, @now)
    assert Leases.scope(retired, @client, last + 42 * 60_000) == post_scope
    refute Leases.scope(retired, @client, @now) == post_scope
    assert Leases.prune(retired, last + 25 * 60 * 60_000).addresses == %{}
  end

  test "invalid IP, MAC, shape or timestamp rejects the entire batch", ctx do
    valid = row(%{"ip" => "fd00::a"})

    for bad <- [
          %{},
          nil,
          "stray",
          Map.delete(row(), "mac"),
          row(%{"hostname" => "never-copy"}),
          row(%{"ip" => 17}),
          row(%{"ip" => "192.0.3.2"}),
          row(%{"ip" => "fd01::1"}),
          row(%{"ip" => "192.0.2"}),
          row(%{"ip" => <<255, 0>>}),
          row(%{"mac" => "01:02:03:04:05:06"}),
          row(%{"mac" => "ff:ff:ff:ff:ff:ff"}),
          row(%{"mac" => "00:00:00:00:00:00"}),
          row(%{"mac" => "02-11-22-ab-cd-ef"}),
          row(%{"mac" => "02:ab:zz:00:00:00"}),
          row(%{"mac" => nil}),
          row(%{"starts_at_ms" => -1}),
          row(%{"starts_at_ms" => @now + 1}),
          row(%{"starts_at_ms" => @now / 1}),
          row(%{"expires_at_ms" => @now - 5_000}),
          row(%{"expires_at_ms" => @now + 366 * 86_400_000 + 1}),
          row(%{"expires_at_ms" => "never"})
        ] do
      assert {:error, :invalid_leases} = Leases.replace(ctx.state, [valid, bad], ctx.local, @now)
    end

    for batch <- [[valid, row(%{"ip" => "fd00:0:0:0:0:0:0:a"})], [row(), row()], :none, %{}] do
      assert {:error, :invalid_leases} = Leases.replace(ctx.state, batch, ctx.local, @now)
    end
  end

  test "even a catch-all network rejects unspecified, mapped, multicast and broadcast IPs", ctx do
    {:ok, all} = Acl.compile(["0.0.0.0/0", "::/0"])

    for ip <- ["0.0.0.0", "224.0.0.1", "255.255.255.255", "::", "::ffff:192.0.2.1", "ff02::1"] do
      assert {:error, :invalid_leases} =
               Leases.replace(ctx.state, [row(%{"ip" => ip})], all, @now)
    end
  end

  test "bounded snapshots and history reject over-capacity without evicting other records", ctx do
    records = for i <- 1..1_025, do: row(%{"ip" => "fd00::" <> Integer.to_string(i, 16)})
    assert {:error, :invalid_leases} = Leases.replace(ctx.state, records, ctx.local, @now)
    assert {:ok, _} = Leases.replace(ctx.state, tl(records), ctx.local, @now)

    step = fn i ->
      mac = if rem(i, 2) == 1, do: @mac, else: @other
      row(%{"mac" => mac, "starts_at_ms" => @now + i})
    end

    state =
      Enum.reduce(1..64, ctx.state, fn i, state ->
        {:ok, next} = Leases.replace(state, [step.(i)], ctx.local, @now + i)
        next
      end)

    assert {:error, :invalid_leases} = Leases.replace(state, [step.(65)], ctx.local, @now + 65)
  end
end
