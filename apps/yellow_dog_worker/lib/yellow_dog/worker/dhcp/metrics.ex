defmodule YellowDog.Worker.Dhcp.Metrics do
  @moduledoc """
  Worker-lifetime counters per family. Keep only the handle in the Worker's
  directory so a listener repair or failed lease commit cannot erase the data.
  """
  @packets 1
  @drops 2
  @errors 3
  @peak 4

  def attach(%{audit_table: table} = service) when is_reference(table) do
    key = {:dhcp_metrics, service["type"]}
    :ets.insert_new(table, {key, new()})
    :ets.lookup_element(table, key, 2)
  end

  def attach(_), do: new()

  defp new, do: :atomics.new(4, signed: false)

  def persistence_error(metrics), do: :atomics.add(metrics, @errors, 1)

  def observe(metrics, result, started) do
    elapsed = System.monotonic_time(:microsecond) - started
    :atomics.add(metrics, @packets, 1)
    if result == :drop, do: :atomics.add(metrics, @drops, 1)
    record_peak(metrics, elapsed, :atomics.get(metrics, @peak))
  end

  defp record_peak(_, elapsed, peak) when elapsed <= peak, do: :ok

  defp record_peak(metrics, elapsed, peak) do
    case :atomics.compare_exchange(metrics, @peak, peak, elapsed) do
      :ok -> :ok
      current -> record_peak(metrics, elapsed, current)
    end
  end

  def snapshot(metrics) do
    %{
      persistence_errors: :atomics.get(metrics, @errors),
      dropped_packets: :atomics.get(metrics, @drops),
      packets: :atomics.get(metrics, @packets),
      max_latency_us: :atomics.get(metrics, @peak)
    }
  end
end
