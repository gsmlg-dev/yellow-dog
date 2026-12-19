defmodule YellowDog.Worker.EventLog do
  @moduledoc """
  Volatile Worker events. Producers submit only screened, redacted fields.
  Metric and rate-limit keys must come from a fixed vocabulary, never requests.

  A producer atomically inserts a slot and its ordered entry in ETS. This
  bounds pending work even if the writer blocks or a producer exits. No event
  messages accumulate in a process mailbox. A busy slot drops the new event.
  Warning and error events can also use dedicated slots. Worker log restarts
  reset the entire window.
  """
  use GenServer
  require Logger

  @important [:warning, :error, :critical, :alert, :emergency]
  @pending {{:"$1", :_, :_}, [{:is_integer, :"$1"}], [:"$_"]}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Best effort. Neither admission nor a successful write implies delivery."
  def emit(%{category: _, level: _, event: _} = event, name \\ __MODULE__) do
    table = :ets.whereis(name)
    {capacity, reserve, max_bytes} = :ets.lookup_element(table, :limits, 2)

    if :erlang.external_size(event) > max_bytes do
      count(:dropped_oversize, 1, table)
    else
      id = :ets.update_counter(table, :ticket, 1)

      unless enqueue(table, id, rem(id, capacity), event) or
               reserve_warning(table, id, reserve, event) do
        count(:dropped_overload, 1, table)
      end
    end

    :ok
  rescue
    # Tables can disappear between any two operations during a restart.
    ArgumentError -> :ok
  end

  defp enqueue(table, id, slot, event) do
    :ets.insert_new(table, [{{:slot, slot}, true}, {id, slot, event}])
  end

  defp reserve_warning(table, id, reserve, %{level: level} = event)
       when level in @important and reserve > 0 do
    priority = :ets.update_counter(table, :priority, 1)
    enqueue(table, id, {:warning, rem(priority, reserve)}, event)
  end

  defp reserve_warning(_, _, _, _), do: false

  def count(key, n \\ 1, name \\ __MODULE__) do
    :ets.update_counter(name, {:counter, key}, n, {{:counter, key}, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Admit up to limit per monotonic second and report previously suppressed events once."
  def admit(key, limit, name \\ __MODULE__) when is_integer(limit) and limit > 0 do
    admit_window(:ets.whereis(name), {:rate, key}, limit)
  rescue
    ArgumentError -> false
  end

  defp admit_window(table, key, limit) do
    now = System.monotonic_time(:second)

    case :ets.lookup(table, key) do
      [] ->
        if :ets.insert_new(table, {key, now, 1}),
          do: {:ok, 0},
          else: admit_window(table, key, limit)

      [{_, second, _}] when second >= now ->
        if :ets.update_counter(table, key, {3, 1}) <= limit, do: {:ok, 0}, else: false

      [{_, _, total} = old] ->
        case :ets.select_replace(table, [{old, [], [{:const, {key, now, 1}}]}]) do
          1 -> {:ok, max(total - limit, 0)}
          0 -> admit_window(table, key, limit)
        end
    end
  end

  @doc "Current counters, including activity independent of successful output."
  def stats(name \\ __MODULE__) do
    table = :ets.whereis(name)
    window = :ets.lookup_element(table, :window, 2)

    table
    |> :ets.match({{:counter, :"$1"}, :"$2"})
    |> Map.new(fn [key, value] -> {key, value} end)
    |> Map.merge(%{
      queued: queued(table),
      recent: :ets.info(window, :size),
      recent_bytes: :ets.lookup_element(table, :recent_bytes, 2)
    })
  rescue
    ArgumentError -> %{}
  end

  defp queued(table), do: :ets.select_count(table, [put_elem(@pending, 2, [true])])

  @doc "Recently processed events in chronological order, independent of output success."
  def recent(name \\ __MODULE__) do
    name
    |> :ets.lookup_element(:window, 2)
    |> :ets.tab2list()
    |> Enum.map(&elem(&1, 2))
  rescue
    ArgumentError -> []
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.get(opts, :name, __MODULE__)
    table = :ets.new(name, [:named_table, :public, :ordered_set, write_concurrency: true])
    window = :ets.new(:recent, [:ordered_set, :protected, read_concurrency: true])
    max_bytes = Keyword.get(opts, :max_event_bytes, 4096)

    limits =
      {Keyword.get(opts, :capacity, 2048), Keyword.get(opts, :warning_reserve, 128), max_bytes}

    :ets.insert(table, [
      {:limits, limits},
      {:ticket, 0},
      {:priority, 0},
      {:window, window},
      {:recent_bytes, 0},
      {{:counter, :sampled_out}, 0},
      {{:counter, :dropped_oversize}, 0},
      {{:counter, :dropped_overload}, 0},
      {{:counter, :output_errors}, 0}
    ])

    state = %{
      table: table,
      window: window,
      recent_limit: Keyword.get(opts, :recent_limit, 1024),
      recent_bytes: Keyword.get(opts, :recent_bytes, 1_048_576),
      used: 0,
      max_bytes: max_bytes,
      batch_size: Keyword.get(opts, :batch_size, 128),
      interval: Keyword.get(opts, :flush_interval, 20),
      writer: Keyword.get(opts, :writer, &IO.write/1),
      report_at: System.monotonic_time(:second),
      reported: 0
    }

    Process.send_after(self(), :flush, state.interval)
    {:ok, state}
  end

  @impl true
  def handle_info(:flush, state) do
    {state, size} = flush(state)
    delay = if size == state.batch_size, do: 0, else: state.interval
    Process.send_after(self(), :flush, delay)
    {:noreply, state}
  end

  # Services stop before this child. Drain their final events within the
  # supervisor shutdown timeout, without following new producers indefinitely.
  @impl true
  def terminate(reason, state) when reason in [:normal, :shutdown],
    do: drain(state, queued(state.table))

  def terminate(_, _), do: :ok

  defp drain(_, 0), do: :ok

  defp drain(state, remaining) do
    {state, size} = flush(state)
    if size > 0 and size < remaining, do: drain(state, remaining - size), else: :ok
  end

  defp flush(state) do
    batch =
      case :ets.select(state.table, [@pending], state.batch_size) do
        :"$end_of_table" -> []
        {entries, _} -> entries
      end

    {state, lines} =
      Enum.reduce(batch, {state, []}, fn {_, _, event}, acc -> process(event, acc) end)

    if lines != [] do
      write(state.table, length(lines), fn -> state.writer.(Enum.reverse(lines)) end)
    end

    # Keep slots reserved until the entire batch has finished writing.
    Enum.each(batch, fn {id, slot, _} ->
      :ets.delete(state.table, id)
      :ets.delete(state.table, {:slot, slot})
    end)

    {report_overload(state), length(batch)}
  end

  defp process(event, {state, lines} = acc) do
    case Jason.encode(event) do
      {:ok, json} when byte_size(json) + 1 <= state.max_bytes ->
        bytes = max(byte_size(json) + 1, :erlang.external_size(event))
        state = remember(state, event, bytes)

        if event.category == :general do
          write(state.table, 1, fn -> Logger.log(event.level, json) end)
          {state, lines}
        else
          {state, [[json, ?\n] | lines]}
        end

      {:ok, _oversize} ->
        count(:dropped_oversize, 1, state.table)
        acc

      {:error, _} ->
        count(:output_errors, 1, state.table)
        acc
    end
  end

  defp write(table, size, fun) do
    if fun.() != :ok, do: count(:output_errors, size, table)
  catch
    _, _ -> count(:output_errors, size, table)
  end

  defp remember(state, _, bytes) when bytes > state.recent_bytes or state.recent_limit == 0,
    do: state

  defp remember(state, event, bytes) do
    if state.used + bytes > state.recent_bytes or
         :ets.info(state.window, :size) >= state.recent_limit do
      [{_, old_size, _}] = :ets.take(state.window, :ets.first(state.window))
      remember(%{state | used: state.used - old_size}, event, bytes)
    else
      :ets.insert(state.window, {System.unique_integer([:monotonic]), bytes, event})
      :ets.insert(state.table, {:recent_bytes, state.used + bytes})
      %{state | used: state.used + bytes}
    end
  end

  defp report_overload(state) do
    now = System.monotonic_time(:second)

    if now > state.report_at do
      total = :ets.lookup_element(state.table, {:counter, :dropped_overload}, 2)
      state = overload_summary(state, total - state.reported)
      %{state | report_at: now, reported: total}
    else
      state
    end
  end

  defp overload_summary(state, 0), do: state

  defp overload_summary(state, dropped) do
    event = %{
      schema_version: 1,
      timestamp: DateTime.to_iso8601(DateTime.utc_now()),
      level: :warning,
      category: :general,
      event: :log_overload,
      worker_id: nil,
      service_id: nil,
      config_revision: nil,
      dropped: dropped
    }

    {state, _} = process(event, {state, []})
    state
  end
end
