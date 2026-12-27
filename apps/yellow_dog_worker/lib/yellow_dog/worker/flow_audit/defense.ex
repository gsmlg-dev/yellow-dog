defmodule YellowDog.Worker.FlowAudit.Defense do
  @moduledoc """
  Worker-local desired set. DNS reads a single scoped ETS entry. A single
  linked task reconciles the external table even if the audit service stops.
  Journal recovery can only remove addresses until a fresh batch arrives.
  """
  use GenServer
  alias YellowDog.Worker.FlowAudit.AliasSync

  def start_link(dir, table), do: GenServer.start_link(__MODULE__, {dir, table})

  def replace(pid, batch, recipient, healthy),
    do: GenServer.call(pid, {:set, batch, recipient, healthy})

  def clear(pid), do: GenServer.call(pid, :clear)

  @impl true
  def init({dir, table}) do
    Process.send_after(self(), :reconcile, 15_000)

    state = %{
      dir: dir,
      table: table,
      rules: [],
      receipt: nil,
      task: nil,
      generation: :atomics.new(1, []),
      last_issue: 0,
      expiry: nil,
      results: %{},
      clean: not AliasSync.pending?(dir)
    }

    {:ok, reconcile(state)}
  end

  @impl true
  def handle_call({:set, %{"issued_at_ms" => t}, _, _}, _, state) when t < state.last_issue,
    do: {:reply, :invalid, state}

  def handle_call({:set, batch, recipient, healthy}, _, state) do
    # Continue to withdraw revoked entries even during a service failure.
    {rules, skipped} =
      if healthy,
        do: {batch["rules"], %{}},
        else: {[], Map.new(batch["rules"], &{&1["id"], "failed"})}

    state = %{
      state
      | receipt: {recipient, batch["nonce"], skipped},
        last_issue: batch["issued_at_ms"]
    }

    {:reply, :ok, install(state, rules) |> notify()}
  end

  def handle_call(:clear, _, state) do
    {:reply, :ok, install(%{state | receipt: nil, last_issue: 0}, [])}
  end

  defp install(state, rules) do
    if state.expiry, do: Process.cancel_timer(state.expiry)
    t = System.system_time(:millisecond)
    rules = Enum.filter(rules, &(&1["expires_at_ms"] > t))
    dns = targets(rules, "dns")

    if map_size(dns) > 0,
      do: :ets.insert(state.table, {:sinkholes, dns}),
      else: :ets.delete(state.table, :sinkholes)

    expiry =
      if rules != [] do
        next = Enum.min(Enum.map(rules, & &1["expires_at_ms"]))
        Process.send_after(self(), :expire, max(1, next - t))
      end

    old = targets(state.rules, "alias")
    state = %{state | rules: rules, expiry: expiry}

    if old == targets(rules, "alias") do
      state
    else
      # Invalidate outstanding reads before another mutation can be sent.
      # A write already in flight must finish before its journal is reconciled.
      :atomics.add(state.generation, 1, 1)
      reconcile(%{state | results: %{}, clean: false})
    end
  end

  defp targets(rules, kind) do
    for %{"kind" => ^kind, "target" => target, "expires_at_ms" => until} <- rules,
        into: %{},
        do: {target, until}
  end

  @impl true
  def handle_info(:expire, state), do: {:noreply, install(state, state.rules)}

  def handle_info(:reconcile, state) do
    Process.send_after(self(), :reconcile, 15_000)
    {:noreply, state |> install(state.rules) |> reconcile()}
  end

  def handle_info({ref, results}, %{task: {%Task{ref: ref}, _, _}} = state) do
    Process.demonitor(ref, [:flush])
    finish(state, results)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: {%Task{ref: ref}, _, _}} = state),
    do: finish(state, :unavailable)

  def handle_info({:timeout, ref}, %{task: {%Task{ref: ref} = task, _, _}} = state) do
    Task.shutdown(task, :brutal_kill)
    finish(state, :unavailable)
  end

  def handle_info(_, state), do: {:noreply, state}

  defp reconcile(%{task: nil, dir: dir} = state) do
    targets = targets(state.rules, "alias")

    if map_size(targets) > 0 or AliasSync.pending?(dir) do
      generation = state.generation
      version = :atomics.get(generation, 1)
      current? = fn -> :atomics.get(generation, 1) == version end

      task =
        Task.async(fn ->
          results = AliasSync.sync(dir, Map.keys(targets), targets, current?)
          if current?.(), do: results, else: :superseded
        end)

      timeout = Process.send_after(self(), {:timeout, task.ref}, 10_000)
      %{state | task: {task, timeout, targets}, clean: false}
    else
      %{state | results: %{}, clean: true}
    end
  end

  defp reconcile(state), do: state

  defp finish(%{task: {_, timer, attempt}} = state, results) do
    Process.cancel_timer(timer)
    state = %{state | task: nil}

    next =
      cond do
        results == :superseded or attempt != targets(state.rules, "alias") ->
          reconcile(state)

        is_map(results) ->
          clean = not Enum.any?(results, fn {_, v} -> v == "removing" end)
          %{state | results: results, clean: clean}

        true ->
          %{state | results: Map.new(attempt, fn {ip, _} -> {ip, "failed"} end), clean: false}
      end

    {:noreply, notify(next)}
  end

  defp notify(%{receipt: nil} = state), do: state

  defp notify(%{receipt: {{owner, channel}, nonce, skipped}} = state) do
    states =
      Map.new(state.rules, fn rule ->
        status =
          case rule["kind"] do
            "dns" -> "applied"
            "alias" -> Map.get(state.results, rule["target"], "pending")
          end

        {rule["id"], status}
      end)

    send(
      owner,
      {:flow_policy_status, channel,
       %{"nonce" => nonce, "states" => Map.merge(states, skipped), "clean" => state.clean}}
    )

    state
  end

  @impl true
  def terminate(_, state) do
    if state.task, do: Task.shutdown(elem(state.task, 0), :brutal_kill)
    :ok
  end

  @impl true
  def format_status(status), do: Map.take(status, [:reason])
end
