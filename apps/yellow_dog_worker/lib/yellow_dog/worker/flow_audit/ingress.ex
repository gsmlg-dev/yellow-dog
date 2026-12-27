defmodule YellowDog.Worker.FlowAudit.Ingress do
  @moduledoc false
  @behaviour Abyss.DatagramHandler

  def open(ip, port, exporter, target) do
    opts = [ip: ip, reuseaddr: false, reuseport: false]
    opts = if tuple_size(ip) == 8, do: [:inet6, {:ipv6_v6only, true} | opts], else: opts

    # A single exporter can deliver many full datagrams at the same instant.
    # Request headroom for bursts and let this endpoint use the full 128-item
    # runtime queue. Keep the existing byte limits and ordered execution.
    case Abyss.Endpoint.start_link(
           transport_module: Abyss.Transport.UDP.Unicast,
           datagram_handler: __MODULE__,
           handler_options: [exporter: exporter, target: target],
           execution: :endpoint,
           udp_buffer_size: 1_048_576,
           runtime_options: [max_key_queue: 128],
           port: port,
           transport_options: opts,
           num_listeners: 1,
           max_packet_size: 8192
         ) do
      {:ok, pid} -> await_binding(pid, {ip, port}, 50)
      {:error, _} -> {:error, :flow_listener_failed}
    end
  end

  defp await_binding(pid, address, attempts) do
    cond do
      Abyss.Endpoint.local_endpoint(pid) == {:ok, address} ->
        {:ok, pid}

      attempts > 0 and Process.alive?(pid) ->
        Process.sleep(20)
        await_binding(pid, address, attempts - 1)

      true ->
        if Process.alive?(pid), do: Abyss.Endpoint.stop(pid, 1_000)
        {:error, :flow_listener_failed}
    end
  end

  @impl true
  def init(opts, _), do: {:ok, {Keyword.fetch!(opts, :exporter), Keyword.fetch!(opts, :target)}}

  @impl true
  def handle_datagram(%Abyss.Datagram{peer: %{addr: ip}, payload: packet}, {ip, target} = state) do
    YellowDog.Worker.FlowAudit.offer(
      target,
      {:datagram, ip, packet, System.system_time(:millisecond)}
    )

    {:ok, state, []}
  end

  def handle_datagram(_, {_, {_, counters}} = state) do
    :atomics.add(counters, 3, 1)
    {:ok, state, []}
  end
end
