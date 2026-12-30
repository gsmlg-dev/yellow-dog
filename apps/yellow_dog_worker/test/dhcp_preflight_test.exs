defmodule YellowDog.Worker.Dhcp.PreflightTest do
  use ExUnit.Case, async: true
  alias YellowDog.Worker.Dhcp.Preflight

  @plan Path.expand("../../yellow_dog_config_spec/test/fixtures/standalone_dhcp.toml", __DIR__)
  @now 1_800_000_000

  @tag :tmp_dir
  test "offline exit codes distinguish clear, overlap and missing evidence", %{tmp_dir: dir} do
    path = Path.join(dir, "inventory.json")
    assert {2, %{verdict: :unknown}} = Preflight.run([], @now)
    assert {2, %{reason: :unreadable_inventory}} = Preflight.run([@plan, path], @now)

    inventory = %{
      "captured_at" => @now,
      "dhcpv4" => family("192.168.1.5"),
      "dhcpv6" => family("fd00:1::5")
    }

    File.write!(path, Jason.encode!(inventory))
    assert {0, %{verdict: :clear}} = Preflight.run([@plan, path], @now)
    assert {2, %{verdict: :unknown}} = Preflight.run([@plan, path], @now + 360)

    data = Jason.encode!(put_in(inventory, ["dhcpv4", "protected"], ["192.168.1.101"]))
    File.write!(path, data)
    assert {1, %{verdict: :conflict}} = Preflight.run([@plan, path], @now)
    assert File.read!(path) == data
    assert File.ls!(dir) == ["inventory.json"]
  end

  defp family(ip) do
    row = %{
      "type" => "IA_NA",
      "address" => ip,
      "state" => 0,
      "expire" => @now + 30,
      "valid_lifetime" => 60
    }

    page = %{"current" => 1, "total" => 1, "rowCount" => 1, "rows" => [row]}
    %{"leases" => page, "protected" => []}
  end
end
