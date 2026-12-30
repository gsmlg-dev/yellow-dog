defmodule YellowDog.ConfigSpec.DhcpReport do
  @moduledoc "Bounded DHCP heartbeat fields shared by the Worker and Management."

  @counts ~w(leases offers declined)a
  @pool ~w(capacity available)a
  @metrics ~w(packets dropped_packets persistence_errors max_latency_us)a
  @fields @counts ++ @pool ++ @metrics
  @errors ~w(dhcp_interface_unavailable dhcp_listener_failed dhcp_clock_changed dhcp_commit_failed dhcp_runtime_unavailable)a
  @codes Enum.map(@errors, &Atom.to_string/1)

  def counters(active) do
    Map.new(@fields, fn key -> {Atom.to_string(key), Map.fetch!(active, key)} end)
  end

  def error({:runtime_exit, :dhcp_commit_failed}), do: "dhcp_commit_failed"
  def error(reason) when reason in @errors, do: Atom.to_string(reason)
  def error(_), do: "dhcp_runtime_unavailable"

  def valid_error?(code), do: code in @codes

  def valid_counters?(report) when is_map(report) do
    # A three-count report supplies no evidence of free capacity.
    bounded?(report, @counts, 8192) and
      (map_size(report) == length(@counts) or
         (map_size(report) == length(@fields) and bounded?(report, @pool, 4096) and
            report["available"] <= report["capacity"] and
            bounded?(report, @metrics, 9_223_372_036_854_775_807) and
            report["dropped_packets"] <= report["packets"]))
  end

  def valid_counters?(_), do: false

  defp bounded?(report, keys, limit) do
    Enum.all?(keys, fn key -> report[Atom.to_string(key)] in 0..limit end)
  end
end
