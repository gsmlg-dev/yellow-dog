defmodule YellowDog.Worker.Dns.ForwarderTest do
  use ExUnit.Case, async: false

  import YellowDog.Worker.Test.DnsLogHelpers

  alias DNS.Message
  alias DNS.Message.Record
  alias YellowDog.Worker.Dns.{Forwarder, Log}
  alias YellowDog.Worker.Test.FakeDnsServer

  @lo {127, 0, 0, 1}

  defp start(handler) do
    {:ok, pid} = FakeDnsServer.start_link(@lo, 0, handler)
    {@lo, FakeDnsServer.port(pid)}
  end

  defp answer(q) do
    record = Record.new("corp.test", <<1::16>>, <<1::16>>, 60, {10, 1, 2, 3})
    header = %{q.header | qr: 1, ra: 1, ancount: 1, arcount: 0}
    DNS.to_iodata(%Message{header: header, qdlist: q.qdlist, anlist: [record]})
  end

  test "a timed-out first forwarder falls through to the second, which is queried with RD=1" do
    test = self()
    silent = start(fn _ -> :drop end)

    good =
      start(fn q ->
        send(test, {:rd, q.header.rd})
        answer(q)
      end)

    assert {:ok, %Message{anlist: [rr]}} =
             Forwarder.resolve([silent, good], "corp.test", 1, timeout: 200)

    assert rr.data.data == {10, 1, 2, 3}
    assert_receive {:rd, 1}
  end

  test "every forwarder timing out is a servfail" do
    servers = [start(fn _ -> :drop end), start(fn _ -> :drop end)]
    assert {:error, :servfail} = Forwarder.resolve(servers, "corp.test", 1, timeout: 200)
  end

  test "a mismatched reply is treated as a failure and the next forwarder is tried" do
    bad = start(fn q -> answer(%{q | header: %{q.header | id: rem(q.header.id + 1, 65_536)}}) end)
    good = start(&answer/1)
    assert {:ok, _} = Forwarder.resolve([bad, good], "corp.test", 1, timeout: 200)
  end

  test "an empty forwarder list is a servfail" do
    assert {:error, :servfail} = Forwarder.resolve([], "corp.test", 1, [])
  end

  test "SERVFAIL and REFUSED fail over to a healthy upstream" do
    for rcode <- [2, 5] do
      bad =
        start(fn q ->
          header = %{q.header | qr: 1, arcount: 0, rcode: DNS.Message.RCode.new(rcode)}
          DNS.to_iodata(%Message{header: header, qdlist: q.qdlist})
        end)

      assert {:ok, %Message{anlist: [_]}} =
               Forwarder.resolve([bad, start(&answer/1)], "corp.test", 1, [])
    end
  end

  test "NXDOMAIN is terminal and does not query another forwarder" do
    owner = self()

    nx =
      start(fn q ->
        header = %{q.header | qr: 1, arcount: 0, rcode: DNS.Message.RCode.new(3)}
        DNS.to_iodata(%Message{header: header, qdlist: q.qdlist})
      end)

    other =
      start(fn q ->
        send(owner, :unwanted_fallback)
        answer(q)
      end)

    assert {:ok, %{header: %{rcode: %{value: <<3::4>>}}}} =
             Forwarder.resolve([nx, other], "corp.test", 1, [])

    refute_received :unwanted_fallback
  end

  test "records the rejected server and retry before a terminal NXDOMAIN" do
    enable_dns_log()
    trace = Log.start(%{log_metadata: %{service_id: "forward"}}, :udp, @lo, [])

    [first, second] =
      for rcode <- [5, 3] do
        start(fn q ->
          header = %{q.header | qr: 1, arcount: 0, rcode: DNS.Message.RCode.new(rcode)}
          DNS.to_iodata(%Message{header: header, qdlist: q.qdlist})
        end)
      end

    assert {:ok, %{header: %{rcode: %{value: <<3::4>>}}}} =
             Forwarder.resolve([first, second, start(&answer/1)], "corp.test", 1,
               trace: trace,
               forward_zone: "test"
             )

    {_, rejected} = first
    {_, terminal} = second
    events = await_dns_events(&(&1[:request_id] == trace.request_id), 3)
    assert Enum.all?(events, &(&1.category == :forward and &1.forward_zone == "test"))

    assert [
             %{event: :attempt, attempt: 1, port: ^rejected, rcode: 5, reason: :upstream_rcode},
             %{event: :retry, attempt: 2, reason: :upstream_rcode},
             %{event: :attempt, attempt: 2, port: ^terminal, rcode: 3}
           ] = events
  end

  test "the total deadline bounds a list of unresponsive forwarders" do
    servers = for _ <- 1..4, do: start(fn _ -> :drop end)

    {elapsed, result} =
      :timer.tc(fn ->
        Forwarder.resolve(servers, "corp.test", 1, timeout: 150, deadline_ms: 240)
      end)

    assert result == {:error, :servfail}
    assert elapsed < 450_000
  end
end
