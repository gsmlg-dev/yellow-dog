defmodule YellowDog.Worker.EventLogTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias YellowDog.Worker.EventLog

  @query %{category: :query, level: :info, event: :query}
  @warning %{category: :general, level: :warning, event: :listener_failed}

  test "general events go to Logger, other categories use JSON Lines in order" do
    parent = self()

    pid =
      start_log(
        writer: fn lines ->
          send(parent, {:output, IO.iodata_to_binary(lines)})
          :ok
        end,
        recent_limit: 2
      )

    response = %{@query | category: :response, event: :response}

    log =
      capture_log(fn ->
        :sys.suspend(pid)
        for event <- [@query, @warning, response], do: EventLog.emit(event, __MODULE__)
        :sys.resume(pid)
        eventually(fn -> EventLog.stats(__MODULE__).queued == 0 end)
      end)

    assert log =~ "listener_failed"
    assert_receive {:output, lines}
    assert String.ends_with?(lines, "\n")

    assert [%{"category" => "query"}, %{"category" => "response"}] =
             lines |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert [@warning, ^response] = EventLog.recent(__MODULE__)
  end

  test "graceful shutdown drains final batches and preserves UTF-8 on standard IO" do
    {:ok, device} = StringIO.open("")
    pid = start_log(flush_interval: 60_000, batch_size: 1)
    Process.group_leader(pid, device)
    event = Map.put(@query, :service_id, "东京")

    log =
      capture_log(fn ->
        EventLog.emit(@query, __MODULE__)
        EventLog.emit(event, __MODULE__)
        EventLog.emit(%{@warning | event: :service_stopped}, __MODULE__)
        stop_supervised!(EventLog)
      end)

    assert log =~ "service_stopped"
    assert {:ok, {"", output}} = StringIO.close(device)

    assert [_, %{"service_id" => "东京"}] =
             output |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
  end

  test "a blocked writer bounds concurrent producers before delivery and reserves warnings" do
    parent = self()

    writer = fn lines ->
      if IO.iodata_to_binary(lines) =~ "blocked" do
        send(parent, :blocked)

        receive do
          :resume -> :ok
        end
      end

      :ok
    end

    pid = start_log(writer: writer, capacity: 4, warning_reserve: 1)
    blocked = %{@query | event: :blocked}
    EventLog.emit(blocked, __MODULE__)
    assert_receive :blocked, 1_000
    assert EventLog.stats(__MODULE__).recent_bytes >= :erlang.external_size(blocked)

    1..8
    |> Task.async_stream(fn _ ->
      for _ <- 1..200, do: EventLog.emit(@query, __MODULE__)
    end)
    |> Enum.each(fn result -> assert {:ok, _} = result end)

    assert %{queued: 4, dropped_overload: 1597} = EventLog.stats(__MODULE__)
    EventLog.emit(@warning, __MODULE__)
    EventLog.emit(@warning, __MODULE__)
    assert %{queued: 5, dropped_overload: 1598} = EventLog.stats(__MODULE__)
    assert {:message_queue_len, 0} = Process.info(pid, :message_queue_len)

    send(pid, :resume)
    eventually(fn -> EventLog.stats(__MODULE__).queued == 0 end)
    assert @warning in EventLog.recent(__MODULE__)

    eventually(fn ->
      Enum.any?(EventLog.recent(__MODULE__), &match?(%{event: :log_overload, dropped: 1598}, &1))
    end)
  end

  test "write errors and malformed events do not poison the next batch" do
    parent = self()

    pid =
      start_log(
        writer: fn lines ->
          bytes = IO.iodata_to_binary(lines)

          cond do
            bytes =~ "raise" ->
              raise "write failed"

            bytes =~ "eio" ->
              {:error, :eio}

            true ->
              send(parent, :recovered)
              :ok
          end
        end,
        batch_size: 1
      )

    for event <- [:raise, :eio, <<255>>, :valid],
        do: EventLog.emit(%{@query | event: event}, __MODULE__)

    assert_receive :recovered, 1_000
    assert EventLog.stats(__MODULE__).output_errors == 3
    assert Process.alive?(pid)
    assert List.last(EventLog.recent(__MODULE__)).event == :valid
  end

  test "size checks include JSON expansion and byte eviction in the recent window" do
    event = Map.put(@query, :id, 1)
    limit = max(:erlang.external_size(event), byte_size(Jason.encode!(event)) + 1)
    start_log(writer: fn _ -> :ok end, max_event_bytes: 200, recent_bytes: limit)
    EventLog.emit(Map.put(@query, :id, String.duplicate("X", 201)), __MODULE__)
    EventLog.emit(Map.put(@query, :id, String.duplicate(<<0>>, 40)), __MODULE__)
    EventLog.emit(event, __MODULE__)
    EventLog.emit(%{event | id: 2}, __MODULE__)
    eventually(fn -> EventLog.stats(__MODULE__).queued == 0 end)

    assert [%{id: 2}] = EventLog.recent(__MODULE__)
    assert %{dropped_oversize: 2, recent_bytes: ^limit} = EventLog.stats(__MODULE__)
  end

  test "a rate-limited event reports suppressed count once in the next window" do
    start_log([])
    current = System.monotonic_time(:second)
    eventually(fn -> System.monotonic_time(:second) > current end)
    assert {:ok, 0} = EventLog.admit(:slow, 1, __MODULE__)
    assert {:ok, 0} = EventLog.admit(:failure, 1, __MODULE__)
    assert false == EventLog.admit(:slow, 1, __MODULE__)
    assert false == EventLog.admit(:slow, 1, __MODULE__)
    Process.sleep(1_010)
    assert {:ok, 2} = EventLog.admit(:slow, 1, __MODULE__)
    assert {:ok, 0} = EventLog.admit(:failure, 1, __MODULE__)
  end

  test "an unavailable sink is a no-op for producers and readers" do
    assert :ok == EventLog.emit(@query, __MODULE__.Absent)
    assert :ok == EventLog.count(:sampled_out, 1, __MODULE__.Absent)
    refute EventLog.admit(:slow, 1, __MODULE__.Absent)
    assert %{} == EventLog.stats(__MODULE__.Absent)
    assert [] == EventLog.recent(__MODULE__.Absent)
  end

  defp start_log(opts), do: start_supervised!({EventLog, [name: __MODULE__] ++ opts})

  defp eventually(fun, attempts \\ 200)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
