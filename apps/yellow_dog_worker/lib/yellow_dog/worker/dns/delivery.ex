defmodule YellowDog.Worker.Dns.Delivery do
  @moduledoc false

  alias YellowDog.Worker.Dns.Log

  # TCP, TLS and QUIC all frame one DNS message with its two-byte length.
  def write_frame(prepared, send_frame) do
    write(prepared, fn wire -> send_frame.(<<byte_size(wire)::16, wire::binary>>) end)
  end

  def write({nil, trace}, _send_packet) do
    Log.finish(trace, :no_reply)
    nil
  end

  # Count only the outcome of the local write. Preserve each transport's
  # original error handling, including exits from a closed QUIC connection.
  def write({wire, trace}, send_packet) do
    try do
      send_packet.(wire)
    catch
      kind, reason ->
        Log.finish(trace, :send_failed)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        Log.finish(trace, if(result == :ok, do: :sent, else: :send_failed))
        result
    end
  end
end
