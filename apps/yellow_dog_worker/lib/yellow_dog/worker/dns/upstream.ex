defmodule YellowDog.Worker.Dns.Upstream do
  @moduledoc false
  # The only path by which the Worker talks to upstream DNS servers.

  alias DNS.Message
  alias DNS.Message.{EDNS0, Header, Question}
  alias YellowDog.Worker.Dns.Log

  @udp_size 1232
  @default_timeout 2_000

  @spec query({:inet.ip_address(), :inet.port_number()}, String.t(), non_neg_integer(), keyword()) ::
          {:ok, Message.t()} | {:error, term()}
  def query({ip, port}, name, type, opts \\ []) do
    rd = Keyword.get(opts, :rd, true)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    id = :crypto.strong_rand_bytes(2)
    packet = build(id, name, type, rd)

    fields = %{
      upstream: ip,
      port: port,
      qname: name,
      qtype: type,
      attempt: Keyword.get(opts, :attempt, 1)
    }

    # RD describes the upstream operation, independently of the client's RD bit.
    context =
      if rd do
        {:forward, Map.put(fields, :forward_zone, opts[:forward_zone])}
      else
        {:recursive, Map.put(fields, :zone, opts[:zone])}
      end

    result =
      exchange(opts[:trace], context, :udp, deadline, fn timeout ->
        with {:ok, wire} <- udp(ip, port, packet, timeout), do: parse(wire, id, name, type)
      end)

    case result do
      {:ok, %{header: %{tc: 1}}} ->
        exchange(opts[:trace], context, :tcp, deadline, fn timeout ->
          tcp({ip, port}, packet, deadline, timeout, id, name, type)
        end)
        |> check_tcp_result()

      other ->
        other
    end
  end

  defp check_tcp_result({:ok, %{header: %{tc: 1}}}), do: {:error, :truncated}
  defp check_tcp_result(result), do: result

  # Count actual transports only. TCP fallback shares the original server
  # ordinal and deadline, but has its own result and duration.
  defp exchange(trace, {category, fields}, transport, deadline, run) do
    with {:ok, timeout} <- remaining(deadline) do
      started = System.monotonic_time(:microsecond)
      result = run.(timeout)
      elapsed = System.monotonic_time(:microsecond) - started

      Log.step(
        trace,
        category,
        :attempt,
        fields
        |> Map.merge(%{transport: transport, duration_us: elapsed})
        |> Map.merge(outcome(result))
      )

      result
    end
  end

  defp outcome({:ok, msg}) do
    <<low::4>> = msg.header.rcode.value
    opt = Enum.find(msg.arlist, &(&1.type.value == <<41::16>>))
    rcode = if opt, do: div(opt.ttl, 0x1000000) * 16 + low, else: low
    fields = %{rcode: rcode, tc: msg.header.tc}

    cond do
      msg.header.tc == 1 -> Map.put(fields, :reason, :truncated)
      rcode not in [0, 3] -> Map.put(fields, :reason, :upstream_rcode)
      true -> fields
    end
  end

  defp outcome({:error, reason}) when is_atom(reason), do: %{reason: reason}
  defp outcome(_), do: %{reason: :transport_error}

  defp build(<<id::16>>, name, type, rd) do
    header = %Header{
      Header.new()
      | id: id,
        rd: if(rd, do: 1, else: 0),
        qdcount: 1,
        arcount: 1
    }

    message = %Message{header: header, qdlist: [Question.new(name, <<type::16>>, <<1::16>>)]}
    DNS.to_iodata(message) <> DNS.to_iodata(EDNS0.new({@udp_size, 0, 0, 0, 0, []}))
  end

  defp udp(ip, port, packet, timeout), do: Abyss.Client.send_recv(ip, port, packet, timeout)

  defp tcp({ip, port}, packet, deadline, timeout, id, name, type) do
    family = if tuple_size(ip) == 8, do: :inet6, else: :inet
    opts = [:binary, family, active: false, packet: 2, send_timeout_close: true]

    with {:ok, sock} <- :gen_tcp.connect(ip, port, opts, timeout) do
      try do
        with {:ok, timeout} <- remaining(deadline),
             :ok <- :inet.setopts(sock, send_timeout: timeout),
             :ok <- :gen_tcp.send(sock, packet),
             {:ok, timeout} <- remaining(deadline),
             {:ok, wire} <- :gen_tcp.recv(sock, 0, timeout) do
          parse(wire, id, name, type)
        end
      after
        :gen_tcp.close(sock)
      end
    end
  end

  defp parse(wire, <<id::16>>, name, type) do
    msg = Message.from_iodata(wire)

    case msg do
      %Message{header: %{id: ^id, qr: 1, opcode: %{value: <<0::4>>}}, qdlist: [q]} ->
        if same_question?(q, name, type), do: {:ok, msg}, else: {:error, :mismatch}

      %Message{} ->
        {:error, :mismatch}
    end
  rescue
    _ -> {:error, :malformed}
  catch
    _, _ -> {:error, :malformed}
  end

  defp same_question?(q, name, type) do
    norm = fn n -> n |> to_string() |> String.trim_trailing(".") |> String.downcase() end

    norm.(q.name) == norm.(name) and q.type.value == <<type::16>> and q.class.value == <<1::16>>
  end

  defp remaining(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      timeout when timeout > 0 -> {:ok, timeout}
      _ -> {:error, :timeout}
    end
  end
end
