defmodule YellowDog.ConfigSpec.LeasePageTest do
  use ExUnit.Case, async: true
  alias YellowDog.ConfigSpec.LeasePage

  @scope %{"worker_id" => "edge", "revision" => 5, "type" => "dhcpv6", "service_id" => "lan6"}
  @row %{
    "ip" => "fd00:1::50",
    "client" => "00030001020000000001/4294967295",
    "reserved" => true,
    "expires_at" => 2_000_000_000
  }

  test "only a complete, scoped and filtered page of confirmed addresses is valid" do
    assert {:ok, opts} = LeasePage.options(%{"q" => " FD00:1:: ", "limit" => 2})
    assert opts == %{"q" => "fd00:1::", "limit" => 2, "page" => 1}
    page = Map.merge(@scope, %{"page" => 1, "limit" => 2, "total" => 1, "leases" => [@row]})
    assert LeasePage.valid?(page, @scope, opts)

    for bad <- [
          %{page | "revision" => 4},
          %{page | "limit" => 1},
          %{page | "total" => 2},
          %{page | "leases" => []},
          %{page | "leases" => [@row, @row], "total" => 2},
          Map.put(page, "metadata", %{})
        ] do
      refute LeasePage.valid?(bad, @scope, opts)
    end

    for row <- [
          %{@row | "ip" => "fd00:2::50"},
          %{@row | "client" => "00030001020000000001/4294967296"},
          %{@row | "client" => "bad/1"},
          %{@row | "expires_at" => -1},
          Map.put(@row, "hostname", "unsolicited")
        ] do
      refute LeasePage.valid?(%{page | "leases" => [row]}, @scope, opts)
    end

    assert LeasePage.valid?(%{page | "page" => 2, "leases" => []}, @scope, %{opts | "page" => 2})
  end

  test "rejects malformed, oversized and unrecognized options" do
    for bad <- [
          nil,
          %{"page" => 8193},
          %{"limit" => 0},
          %{"q" => <<255>>},
          %{"q" => String.duplicate("a", 129)},
          %{"service_id" => "lan4"}
        ] do
      assert {:error, :invalid_query} = LeasePage.options(bad)
    end
  end
end
