defmodule YellowDog.Worker.Dns.Forwarder do
  @moduledoc false
  # Forward-only resolution: try each forwarder in order with RD=1; any error
  # (timeout, mismatch, malformed) moves on to the next. Never falls back to recursion.

  alias YellowDog.Worker.Dns.Upstream

  @spec resolve(
          [{:inet.ip_address(), :inet.port_number()}],
          String.t(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, DNS.Message.t()} | {:error, :servfail}
  def resolve(servers, name, type, opts) do
    timeout = Keyword.get(opts, :timeout, 2_000)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :deadline_ms, 5_000)

    Enum.reduce_while(servers, {:error, :servfail}, fn server, failure ->
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:halt, failure}
      else
        case Upstream.query(server, name, type, rd: true, timeout: min(timeout, remaining)) do
          {:ok, %{header: %{rcode: %{value: <<rcode::4>>}}} = message} when rcode in [0, 3] ->
            authority = Enum.map(message.nslist, &negative_soa/1)
            {:halt, {:ok, %{message | nslist: authority}}}

          _ ->
            {:cont, failure}
        end
      end
    end)
  end

  defp negative_soa(
         %{type: %{value: <<6::16>>}, data: %{data: {_, _, _, _, _, _, minimum}}} = rr
       ),
       do: %{rr | ttl: min(rr.ttl, minimum)}

  defp negative_soa(rr), do: rr
end
