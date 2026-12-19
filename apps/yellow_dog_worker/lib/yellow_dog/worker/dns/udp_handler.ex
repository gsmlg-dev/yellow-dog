defmodule YellowDog.Worker.Dns.UdpHandler do
  @moduledoc false
  @behaviour Abyss.DatagramHandler

  alias YellowDog.Worker.Dns.{Log, Resolver}

  @impl Abyss.DatagramHandler
  def init(options, _context), do: {:ok, Keyword.fetch!(options, :adapter)}

  @impl Abyss.DatagramHandler
  def handle_datagram(%Abyss.Datagram{payload: packet, peer: %{addr: ip}}, adapter) do
    actions =
      case safe_snapshot(adapter) do
        {:ok, context} ->
          {wire, trace} = Resolver.prepare(packet, context, :udp, ip)
          Log.finish(trace, if(wire, do: :handed_off, else: :no_reply))
          if wire, do: [{:reply, wire}], else: []

        _ ->
          []
      end

    {:ok, adapter, actions}
  end

  defp safe_snapshot(adapter) do
    GenServer.call(adapter, :snapshot, 2_000)
  catch
    :exit, _ -> {:error, :adapter_unavailable}
  end
end
