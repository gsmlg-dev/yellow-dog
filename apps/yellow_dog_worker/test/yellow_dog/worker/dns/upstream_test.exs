defmodule YellowDog.Worker.Dns.UpstreamTest do
  use ExUnit.Case, async: false

  import YellowDog.Worker.Test.DnsLogHelpers

  alias DNS.Message
  alias DNS.Message.Record
  alias YellowDog.Worker.Dns.{Log, Upstream}
  alias YellowDog.Worker.Test.FakeDnsServer

  @lo {127, 0, 0, 1}

  defp a_record(name, n),
    do: Record.new(name, <<1::16>>, <<1::16>>, 60, {10, 0, div(n, 256), rem(n, 256)})

  # Build a response to `query` with the given answers and header overrides.
  defp reply(query, answers, overrides \\ %{}) do
    header =
      Map.merge(
        %{query.header | qr: 1, ra: 1, ancount: length(answers), arcount: 0},
        overrides
      )

    DNS.to_iodata(%Message{header: header, qdlist: query.qdlist, anlist: answers})
  end

  defp start(handler) do
    {:ok, pid} = FakeDnsServer.start_link(@lo, 0, handler)
    {@lo, FakeDnsServer.port(pid)}
  end

  test "returns a normal A answer and sends EDNS0 with size 1232" do
    test = self()

    server =
      start(fn q ->
        send(test, {:query, q})
        reply(q, [a_record("example.com", 1)])
      end)

    assert {:ok, %Message{anlist: [rr]}} = Upstream.query(server, "example.com", 1, [])
    assert to_string(rr.data) =~ "10.0.0.1"
    assert_receive {:query, q}
    assert q.header.rd == 1
    assert [%{type: type, class: class}] = q.arlist
    assert type.value == <<41::16>>
    assert class.value == <<1232::16>>
  end

  test "different response id is a mismatch" do
    server = start(fn q -> reply(q, [], %{id: rem(q.header.id + 1, 65_536)}) end)
    assert {:error, :mismatch} = Upstream.query(server, "example.com", 1, [])
  end

  test "different question name is a mismatch, case is ignored" do
    other =
      start(fn q ->
        DNS.to_iodata(%Message{
          header: %{q.header | qr: 1, arcount: 0},
          qdlist: [DNS.Message.Question.new("other.com", <<1::16>>, <<1::16>>)]
        })
      end)

    assert {:error, :mismatch} = Upstream.query(other, "example.com", 1, [])

    upper =
      start(fn q ->
        DNS.to_iodata(%Message{
          header: %{q.header | qr: 1, arcount: 0},
          qdlist: [DNS.Message.Question.new("EXAMPLE.Com", <<1::16>>, <<1::16>>)]
        })
      end)

    assert {:ok, _} = Upstream.query(upper, "example.com", 1, [])
  end

  test "no reply times out" do
    server = start(fn _ -> :drop end)
    {us, result} = :timer.tc(fn -> Upstream.query(server, "example.com", 1, timeout: 200) end)
    assert result == {:error, :timeout}
    assert us >= 190_000 and us < 1_500_000
  end

  test "TC=1 over UDP retries over TCP and returns all 40 records" do
    enable_dns_log()
    trace = Log.start(%{log_metadata: %{service_id: "upstream"}}, :udp, @lo, [])

    server =
      start(fn q, {transport, _peer} ->
        case transport do
          :udp -> reply(q, [], %{tc: 1})
          :tcp -> reply(q, Enum.map(1..40, &a_record("example.com", &1)))
        end
      end)

    assert {:ok, %Message{anlist: answers}} =
             Upstream.query(server, "example.com", 1, trace: trace, attempt: 2)

    assert length(answers) == 40
    events = await_dns_events(&(&1[:request_id] == trace.request_id), 2)

    assert [
             %{event: :attempt, attempt: 2, transport: :udp, tc: 1, reason: :truncated},
             %{event: :attempt, attempt: 2, transport: :tcp, tc: 0, rcode: 0}
           ] = events

    assert Enum.all?(events, &(&1.category == :forward and &1.duration_us >= 0))
  end

  test "rd: false clears RD" do
    test = self()

    server =
      start(fn q ->
        send(test, {:rd, q.header.rd})
        reply(q, [])
      end)

    assert {:ok, _} = Upstream.query(server, "example.com", 1, rd: false)
    assert_receive {:rd, 0}
  end

  test "a reply from a different source port is ignored" do
    server =
      start(fn q, {:udp, peer} ->
        {cip, cport} = peer
        {:ok, other} = :gen_udp.open(0, [:binary, ip: @lo])
        :gen_udp.send(other, cip, cport, reply(q, [a_record("example.com", 1)]))
        :gen_udp.close(other)
        :drop
      end)

    assert {:error, :timeout} = Upstream.query(server, "example.com", 1, timeout: 300)
  end

  test "garbage reply is malformed" do
    server = start(fn _ -> <<1, 2, 3>> end)
    assert {:error, :malformed} = Upstream.query(server, "example.com", 1, [])
  end

  test "UDP and TCP fallback share one timeout budget" do
    server =
      start(fn q, {transport, _peer} ->
        case transport do
          :udp ->
            Process.sleep(140)
            reply(q, [], %{tc: 1})

          :tcp ->
            Process.sleep(400)
            :drop
        end
      end)

    {elapsed, result} =
      :timer.tc(fn ->
        Upstream.query(server, "example.com", 1, timeout: 200)
      end)

    assert result == {:error, :timeout}
    assert elapsed < 300_000
  end

  test "TCP fallback uses the upstream IPv6 address family" do
    ip = {0, 0, 0, 0, 0, 0, 0, 1}

    {:ok, server} =
      FakeDnsServer.start_link(ip, 0, fn q, {transport, _peer} ->
        case transport do
          :udp -> reply(q, [], %{tc: 1})
          :tcp -> reply(q, [a_record("example.com", 8)])
        end
      end)

    assert {:ok, %Message{anlist: [%{data: %{data: {10, 0, 0, 8}}}]}} =
             Upstream.query({ip, FakeDnsServer.port(server)}, "example.com", 1, [])
  end

  test "a truncated TCP answer is an upstream failure" do
    server = start(fn q -> reply(q, [], %{tc: 1}) end)
    assert {:error, :truncated} = Upstream.query(server, "example.com", 1, [])
  end
end
