defmodule YellowDog.Worker.Dns.Forwarder do
  @moduledoc false
  # Forward-only resolution: try each forwarder in order with RD=1; any error
  # (timeout, mismatch, malformed) moves on to the next. Never falls back to recursion.

  alias YellowDog.Worker.Dns.{Log, Upstream}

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
    trace = opts[:trace]
    zone = opts[:forward_zone]

    servers
    |> Enum.reduce_while({:error, :no_servers, 0}, fn server, {:error, reason, tried} ->
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:halt, {:error, :deadline, tried}}
      else
        if tried > 0 do
          Log.step(trace, :forward, :retry, %{
            forward_zone: zone,
            attempt: tried + 1,
            reason: reason
          })
        end

        request = [
          rd: true,
          timeout: min(timeout, remaining),
          trace: trace,
          forward_zone: zone,
          attempt: tried + 1
        ]

        case Upstream.query(server, name, type, request) do
          {:ok, %{header: %{rcode: %{value: <<rcode::4>>}}} = message} when rcode in [0, 3] ->
            authority = Enum.map(message.nslist, &negative_soa/1)
            {:halt, {:ok, %{message | nslist: authority}}}

          {:ok, _} ->
            {:cont, {:error, :upstream_rcode, tried + 1}}

          {:error, reason} ->
            code = if is_atom(reason), do: reason, else: :transport_error
            {:cont, {:error, code, tried + 1}}
        end
      end
    end)
    |> case do
      {:error, reason, tried} ->
        Log.step(trace, :forward, :failure, %{forward_zone: zone, attempt: tried, reason: reason})
        {:error, :servfail}

      success ->
        success
    end
  end

  defp negative_soa(
         %{type: %{value: <<6::16>>}, data: %{data: {_, _, _, _, _, _, minimum}}} = rr
       ),
       do: %{rr | ttl: min(rr.ttl, minimum)}

  defp negative_soa(rr), do: rr
end
