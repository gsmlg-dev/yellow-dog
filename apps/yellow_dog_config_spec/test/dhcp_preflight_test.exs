defmodule YellowDog.ConfigSpec.DhcpPreflightTest do
  use ExUnit.Case, async: true

  alias YellowDog.ConfigSpec
  alias YellowDog.ConfigSpec.DhcpPreflight

  @plan File.read!(Path.join(__DIR__, "fixtures/standalone_dhcp.toml"))
  @now 1_800_000_000

  defp lease(ip) do
    %{"address" => ip, "state" => 0, "expire" => @now + 60, "valid_lifetime" => 600}
  end

  defp grid(rows) do
    n = length(rows)
    %{"current" => 1, "total" => n, "rowCount" => n, "stats" => %{"total" => n}, "rows" => rows}
  end

  defp inventory do
    v6 = Map.put(lease("fd00:1::60"), "type", "IA_NA")

    %{
      "captured_at" => @now - 10,
      "dhcpv4" => %{"leases" => grid([lease("192.168.1.110")]), "protected" => ["192.168.1.5"]},
      "dhcpv6" => %{"leases" => grid([v6]), "protected" => []}
    }
  end

  defp check(snapshot, plan \\ @plan),
    do: DhcpPreflight.check(plan, Jason.encode!(snapshot), @now)

  test "checks staged families, dynamic endpoints and out-of-range reservations without identities" do
    rows = [
      %{lease("192.168.1.111") | "expire" => @now - 10},
      lease("192.168.1.110"),
      Map.put(lease("192.168.1.100"), "hwaddr", "02:ab:cd:ef:01:02"),
      lease("192.168.1.199"),
      lease("192.168.1.50")
    ]

    snapshot =
      inventory()
      |> put_in(["dhcpv4", "leases"], grid(rows))
      |> put_in(["dhcpv6", "protected"], ["FD00:1:0:0:0:0:0:50", "fd00:1::100"])

    staged = String.replace(@plan, "running", "stopped")
    assert {:ok, %{verdict: :conflict, families: families} = report} = check(snapshot, staged)

    assert families["dhcpv4"].examples == [
             %{source: :leases, row: 3, claim: :dynamic},
             %{source: :leases, row: 4, claim: :dynamic},
             %{source: :leases, row: 5, claim: :reservation}
           ]

    assert families["dhcpv6"].examples == [
             %{source: :protected, row: 1, claim: :reservation},
             %{source: :protected, row: 2, claim: :dynamic}
           ]

    refute Jason.encode!(report) =~ ~r/192\.168|fd00:|02:ab|lan-node|00030001/
  end

  test "a clear report identifies the exact plan and covers all configured families" do
    assert {:ok, plan} = ConfigSpec.decode(@plan)
    assert {:ok, digest} = ConfigSpec.plan_digest(plan)
    assert {:ok, %{verdict: :clear, revision: 1, digest: ^digest}} = check(inventory())
    assert {:ok, single} = ConfigSpec.encode(%{plan | "services" => [hd(plan["services"])]})
    assert {:ok, %{verdict: :clear}} = check(Map.delete(inventory(), "dhcpv6"), single)
    assert {:error, _} = check(inventory(), single)
    assert {:ok, empty} = ConfigSpec.encode(%{plan | "services" => []})
    assert {:error, %{reason: :no_dhcp_service}} = check(inventory(), empty)
    assert {:error, %{reason: :invalid_plan}} = check(inventory(), "secret")
  end

  test "protects declined, infinite and unexpired addresses at capture time even without a MAC" do
    rows = [
      %{lease("192.168.1.101") | "state" => 1, "expire" => @now - 11},
      %{
        lease("192.168.1.102")
        | "valid_lifetime" => 0xFFFFFFFF,
          "expire" => @now + 0xFFFFFFFF - 100
      },
      %{lease("192.168.1.103") | "expire" => @now - 1},
      %{lease("192.168.1.104") | "state" => 2, "expire" => @now - 10}
    ]

    assert {:ok, %{families: %{"dhcpv4" => %{conflicts: 3}}}} =
             check(put_in(inventory(), ["dhcpv4", "leases"], grid(rows)))
  end

  test "includes plan infrastructure in allocation checks" do
    plan = String.replace(@plan, ~s(["192.168.1.2"]), ~s(["192.168.1.102"]))
    snapshot = put_in(inventory(), ["dhcpv4", "leases"], grid([lease("192.168.1.2")]))
    assert {:ok, %{families: %{"dhcpv4" => %{examples: hits}}}} = check(snapshot, plan)

    assert hits == [
             %{source: :leases, row: 1, claim: :infrastructure},
             %{source: :dns_servers, row: 1, claim: :dynamic}
           ]
  end

  test "refuses incomplete, empty, stale or ambiguous snapshots, including duplicate JSON keys" do
    snapshot = inventory()
    grid = snapshot["dhcpv4"]["leases"]

    for value <- [
          %{},
          Map.delete(snapshot, "dhcpv6"),
          Map.put(snapshot, "dhcvp4", %{}),
          %{snapshot | "captured_at" => @now + 1},
          %{snapshot | "captured_at" => @now - 301},
          put_in(snapshot, ["dhcpv4", "protected"], ["fd00:1::5"]),
          put_in(snapshot, ["dhcpv6", "protected"], [123]),
          update_in(snapshot, ["dhcpv6"], &Map.delete(&1, "protected"))
        ] do
      assert {:error, _} = check(value)
    end

    for invalid <- [
          grid([]),
          %{grid | "rowCount" => 2},
          %{grid | "total" => 2},
          %{grid | "current" => 2},
          %{grid | "stats" => %{"total" => 2}},
          Map.put(grid, "error", "backend unavailable"),
          grid(List.duplicate(lease("192.168.1.111"), 2))
        ] do
      assert {:error, %{family: "dhcpv4"}} =
               check(put_in(snapshot, ["dhcpv4", "leases"], invalid))
    end

    for json <- [
          "{",
          ~s({"captured_at":1,"captured_at":2}),
          Jason.encode!(snapshot) <> "{}",
          <<255>>
        ] do
      assert {:error, _} = DhcpPreflight.check(@plan, json, @now)
    end
  end

  test "an unknown record in one family prevents partial success" do
    row = Map.put(lease("fd00:1::100"), "type", "IA_NA")

    for invalid <- [
          %{row | "type" => "IA_PD"},
          Map.delete(row, "type"),
          %{row | "state" => 3},
          %{row | "state" => 2},
          %{row | "address" => "fd00:1::gg"},
          %{row | "address" => "192.168.1.111"},
          %{row | "expire" => @now + 600},
          %{row | "expire" => 600},
          %{row | "valid_lifetime" => 0},
          Map.delete(row, "expire")
        ] do
      assert {:error, %{family: "dhcpv6", reason: :invalid_lease}} =
               check(put_in(inventory(), ["dhcpv6", "leases"], grid([invalid])))
    end
  end
end
