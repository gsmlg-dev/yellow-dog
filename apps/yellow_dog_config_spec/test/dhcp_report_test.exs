defmodule YellowDog.ConfigSpec.DhcpReportTest do
  use ExUnit.Case, async: true
  alias YellowDog.ConfigSpec.DhcpReport

  test "a report contains only bounded counts and never runtime details" do
    active = %{
      leases: 0,
      offers: 0,
      declined: 0,
      capacity: 4096,
      available: 4096,
      packets: 200,
      dropped_packets: 1,
      max_latency_us: 123,
      persistence_errors: 0,
      owned_pids: [self()],
      client: "private"
    }

    report = DhcpReport.counters(active)
    assert map_size(report) == 9
    assert DhcpReport.valid_counters?(report)
    assert DhcpReport.valid_counters?(Map.take(report, ~w(leases offers declined)))

    for bad <- [
          Map.delete(report, "packets"),
          Map.put(report, "client", "secret"),
          %{report | "available" => -1},
          %{report | "capacity" => 4097},
          %{report | "capacity" => 100},
          %{report | "max_latency_us" => 2.5},
          %{report | "dropped_packets" => 201},
          %{report | "persistence_errors" => "unknown"}
        ] do
      refute DhcpReport.valid_counters?(bad)
    end

    assert DhcpReport.error({:runtime_exit, :dhcp_commit_failed}) == "dhcp_commit_failed"
    assert DhcpReport.error({:unexpected, "addresses"}) == "dhcp_runtime_unavailable"
    refute DhcpReport.valid_error?("unknown")
  end
end
