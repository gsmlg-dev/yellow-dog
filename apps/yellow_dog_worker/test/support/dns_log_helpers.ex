defmodule YellowDog.Worker.Test.DnsLogHelpers do
  @moduledoc false
  alias YellowDog.Worker.Dns.Log
  alias YellowDog.Worker.EventLog

  # Use only in non-async tests. Filter the shared window by request or unique fixture.
  def enable_dns_log(overrides \\ %{}) do
    defaults = %{sample_rate: 1.0, details: true, reveal_names: true, reveal_clients: true}
    :ok = Log.configure(Map.merge(defaults, overrides), 60)
    ExUnit.Callbacks.on_exit(&Log.reset/0)
  end

  def await_dns_events(filter, count) do
    wait(filter, count, System.monotonic_time(:millisecond) + 2_000)
  end

  defp wait(filter, count, deadline) do
    events = Enum.filter(EventLog.recent(), filter)

    cond do
      length(events) >= count ->
        events

      System.monotonic_time(:millisecond) >= deadline ->
        ExUnit.Assertions.flunk("Expected #{count} DNS events, got #{inspect(events)}")

      true ->
        Process.sleep(10)
        wait(filter, count, deadline)
    end
  end
end
