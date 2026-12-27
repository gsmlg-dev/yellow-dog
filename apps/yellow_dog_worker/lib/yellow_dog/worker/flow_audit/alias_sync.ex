defmodule YellowDog.Worker.FlowAudit.AliasSync do
  @moduledoc """
  Reconcile one dedicated, externally managed OPNsense PF alias.

  The Worker must be its only writer. The API has no compare-and-set or
  entry ownership field. Never claim an existing address. Before each add,
  durably record the IP and destination identity so a lost reply or interrupted
  task cannot orphan a later removal. Never replay a journal as desired state.
  """
  alias YellowDog.ConfigSpec.FlowPolicy
  alias YellowDog.Worker.FileOps
  alias YellowDog.Worker.FlowAudit.OPNsense.{AliasTable, Settings}

  @file_name "flow-audit-alias-state.json"
  @max_ips FlowPolicy.limit()
  @timeout_ms 8_000

  def pending?(dir) when is_binary(dir),
    do: File.lstat(Path.join(dir, @file_name)) != {:error, :enoent}

  def pending?(_), do: false

  @doc "Return per-IP runtime states. An unreadable journal must never mean removal."
  def sync(dir, ips, expiries \\ %{}, current? \\ fn -> true end)

  def sync(dir, ips, expiries, current?)
      when is_binary(dir) and is_list(ips) and length(ips) <= @max_ips and is_map(expiries) do
    with true <- Enum.all?(ips, &FlowPolicy.valid_ip?/1) do
      lock = {{__MODULE__, Path.expand(dir)}, self()}

      desired = ips |> Enum.uniq() |> Enum.filter(&live?(&1, expiries))
      run = fn -> reconcile(dir, desired, expiries, current?) end

      case :global.trans(lock, run, [node()], 0) do
        :aborted -> :unavailable
        result -> result
      end
    else
      _ -> :unavailable
    end
  catch
    _, _ -> :unavailable
  end

  def sync(_, _, _, _), do: :unavailable

  defp reconcile(dir, ips, expiries, current?) do
    path = Path.join(dir, @file_name)

    case load(path) do
      {:ok, nil, []} when ips == [] ->
        %{}

      {:ok, scope, owned} ->
        deadline = System.monotonic_time(:millisecond) + @timeout_ms

        with {:ok, table} <- AliasTable.open(dir, deadline, current?),
             true <- scope in [nil, table.scope],
             {:ok, members} <- AliasTable.members(table) do
          desired = Enum.filter(ips, &live?(&1, expiries))
          {owned, pending} = remove(table, path, members, owned, desired)
          add(table, path, members, owned, pending, desired, expiries)
        else
          _ ->
            Map.merge(status(owned, "removing"), status(ips, "failed"))
        end

      :error ->
        :unavailable
    end
  end

  defp remove(table, path, members, owned, desired) do
    stale = owned -- desired

    {pending, released} =
      Enum.split_with(stale, fn ip ->
        if MapSet.member?(members, ip) do
          with :ok <- AliasTable.change(table, :delete, ip),
               {:ok, next} <- AliasTable.members(table) do
            MapSet.member?(next, ip) or not AliasTable.absent?(table, ip)
          else
            _ -> true
          end
        else
          not AliasTable.absent?(table, ip)
        end
      end)

    remaining = owned -- released

    if released == [] or save(path, table.scope, remaining) == :ok,
      do: {remaining, status(pending, "removing")},
      else: {owned, status(stale, "removing")}
  end

  defp add(table, path, members, owned, pending, desired, expiries) do
    {result, _owned} =
      Enum.reduce(desired, {pending, owned}, fn ip, {states, entries} ->
        {state, next} =
          cond do
            MapSet.member?(members, ip) ->
              {if(ip in entries, do: "applied", else: "preexisting"), entries}

            length(entries) >= @max_ips and ip not in entries ->
              {"pending", entries}

            not live?(ip, expiries) or not AliasTable.absent?(table, ip) or not table.current?.() ->
              {"failed", entries}

            true ->
              claim(table, path, entries, ip, expiries)
          end

        {Map.put(states, ip, state), next}
      end)

    result
  end

  defp claim(table, path, entries, ip, expiries) do
    owned = Enum.uniq([ip | entries])

    # A previous attempt may have renamed the journal but failed to sync its
    # directory. Require a fresh durability barrier on every add, even retries.
    if save(path, table.scope, owned) == :ok do
      with true <- live?(ip, expiries),
           :ok <- AliasTable.change(limit_deadline(table, expiries[ip]), :add, ip),
           {:ok, next} <- AliasTable.members(table),
           true <- MapSet.member?(next, ip) do
        {"applied", owned}
      else
        _ -> {"failed", owned}
      end
    else
      {"failed", entries}
    end
  end

  defp limit_deadline(table, nil), do: table

  defp limit_deadline(table, expiry) do
    deadline = System.monotonic_time(:millisecond) + (expiry - System.system_time(:millisecond))
    %{table | deadline: min(table.deadline, deadline)}
  end

  defp live?(ip, expiries) do
    expiry = expiries[ip]
    map_size(expiries) == 0 or (is_integer(expiry) and expiry > System.system_time(:millisecond))
  end

  defp status(ips, value), do: Map.new(ips, &{&1, value})

  defp load(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, nil, []}

      _ ->
        with {:ok, %{"scope" => scope, "owned" => ips, "version" => 1} = journal}
             when map_size(journal) == 3 and length(ips) in 1..@max_ips <- Settings.read(path),
             true <- is_binary(scope) and Regex.match?(~r/\A[a-f0-9]{64}\z/, scope),
             true <- Enum.all?(ips, &FlowPolicy.valid_ip?/1) and Enum.uniq(ips) == ips do
          {:ok, scope, ips}
        else
          _ -> :error
        end
    end
  end

  defp save(path, _, []) do
    with :ok <- File.rm(path), do: FileOps.sync_path(Path.dirname(path))
  end

  defp save(path, scope, ips) do
    data = Jason.encode!(%{version: 1, scope: scope, owned: ips})
    temp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12))

    try do
      with :ok <- FileOps.write_private_synced(temp, data),
           :ok <- FileOps.rename(temp, path),
           do: FileOps.sync_path(Path.dirname(path))
    after
      File.rm(temp)
    end
  end
end
