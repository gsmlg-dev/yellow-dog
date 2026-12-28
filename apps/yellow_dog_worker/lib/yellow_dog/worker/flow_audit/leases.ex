defmodule YellowDog.Worker.FlowAudit.Leases do
  @moduledoc """
  Collector-local DHCP identity history, indexed by address and event time.

  Each full snapshot is applied atomically. Active intervals are half-open.
  An omission ends an active binding at snapshot time. A newer MAC can take
  over at its declared start, but cannot rewrite a previously confirmed
  binding. Contiguous renewals retain the earliest confirmed start. Missing
  intervals remain unbound. A backwards clock cannot roll back the index.

  Keep ended intervals for 40 minutes for delayed exports. Retain the last
  retired boundary for the maximum DNS retention period to isolate fallback
  IP evidence. Reject snapshots exceeding 1,024 rows, 8,192 tracked addresses,
  8,192 retained intervals or 64 intervals on one IP. A new collector uses
  a fresh pseudonym key. Raw MAC addresses never enter the index.
  """

  alias YellowDog.Worker.Dns.Acl

  @max_rows 1_024
  @max_entries 8_192
  @per_ip 64
  @history_ms 40 * 60_000
  @gap_ms (24 * 60 + 35) * 60_000
  @max_future_ms 366 * 86_400_000
  @mac ~r/\A(?:[A-Fa-f0-9]{2}:){5}[A-Fa-f0-9]{2}\z/

  @derive {Inspect, only: [:clock]}
  defstruct [:key, :observed, clock: 0, addresses: %{}]

  # Keep the start of the latest renewal as well as the start of the continuous
  # binding. A delayed older snapshot must not shorten a renewed lease.
  @typep interval :: {non_neg_integer(), pos_integer(), String.t(), non_neg_integer()}
  @opaque t :: %__MODULE__{
            key: binary(),
            observed: non_neg_integer() | nil,
            clock: non_neg_integer(),
            addresses: %{:inet.ip_address() => {pos_integer() | nil, [interval()]}}
          }

  @spec new() :: t()
  def new, do: %__MODULE__{key: :crypto.strong_rand_bytes(32)}

  @doc "True when no current, past or retired binding can change attribution."
  def empty?(%__MODULE__{addresses: addresses}), do: map_size(addresses) == 0

  @doc "Install a complete local snapshot. Valid expired rows count as absent."
  @spec replace(t(), list(), Acl.t(), non_neg_integer()) ::
          {:ok, t()} | {:error, :invalid_leases}
  def replace(%__MODULE__{} = state, rows, %Acl{} = local, now)
      when is_integer(now) and now >= state.clock and length(rows) <= @max_rows do
    with {:ok, active} <- validate(rows, local, state.key, now),
         state = prune(state, now),
         {:ok, next} <- reconcile(state, active, now),
         true <- state.observed != now or next == state.addresses,
         true <- map_size(next) <= @max_entries,
         true <-
           Enum.sum_by(next, fn {_, {_, intervals}} -> length(intervals) end) <= @max_entries do
      {:ok, %{state | observed: now, addresses: next}}
    else
      _ -> {:error, :invalid_leases}
    end
  end

  def replace(_, _, _, _), do: {:error, :invalid_leases}

  defp validate(rows, local, key, now) do
    Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, acc} ->
      with {:ok, ip, interval} <- parse(row, local, key, now),
           false <- Map.has_key?(acc, ip) do
        {:cont, {:ok, Map.put(acc, ip, interval)}}
      else
        _ -> {:halt, :invalid}
      end
    end)
  end

  defp parse(
         %{"ip" => addr, "mac" => mac, "starts_at_ms" => first, "expires_at_ms" => last} = row,
         local,
         key,
         now
       )
       when map_size(row) == 4 and is_binary(addr) and byte_size(addr) in 1..45 and
              is_binary(mac) and byte_size(mac) == 17 and is_integer(first) and first >= 0 and
              first <= now and is_integer(last) and first < last and last <= now + @max_future_ms do
    with {:ok, ip} <- :inet.parse_strict_address(:binary.bin_to_list(addr)),
         true <- unicast?(ip) and Acl.allowed?(local, ip),
         true <- Regex.match?(@mac, mac),
         {:ok, <<_::7, 0::1, _::40>> = bytes} <-
           Base.decode16(String.replace(mac, ":", ""), case: :mixed),
         true <- bytes != <<0::48>> do
      {:ok, ip, if(last > now, do: {first, last, label(key, bytes), first})}
    else
      _ -> :invalid
    end
  end

  defp parse(_, _, _, _), do: :invalid

  defp unicast?({first, _, _, _}), do: first in 1..223
  defp unicast?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp unicast?({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: false
  defp unicast?({first, _, _, _, _, _, _, _}), do: first < 0xFF00

  defp label(key, bytes) do
    <<tag::binary-size(8), _::binary>> = :crypto.mac(:hmac, :sha256, key, bytes)
    "dhcp-" <> Base.encode16(tag, case: :lower)
  end

  defp reconcile(state, active, now) do
    closed =
      Map.new(state.addresses, fn
        {ip, {gap, [{first, last, id, renewed} | rest]}} = entry when last > now ->
          if active[ip], do: entry, else: {ip, {gap, [{first, now, id, renewed} | rest]}}

        entry ->
          entry
      end)

    Enum.reduce_while(active, {:ok, closed}, fn
      {_, nil}, acc ->
        {:cont, acc}

      {ip, interval}, {:ok, acc} ->
        {gap, history} = Map.get(acc, ip, {nil, []})

        case merge(history, interval, gap, state.observed) do
          entries when is_list(entries) and length(entries) <= @per_ip ->
            {:cont, {:ok, Map.put(acc, ip, {gap, entries})}}

          _ ->
            {:halt, :invalid}
        end
    end)
  end

  defp merge([], {first, _, _, _} = entry, gap, _) when is_nil(gap) or first >= gap,
    do: [entry]

  # Never extend a lease backwards or bridge a known gap after removal.
  defp merge([{from, until, id, renewed} | rest], {first, last, id, _}, _, observed)
       when first >= renewed and first <= until and until > observed and
              (first > renewed or last >= until),
       do: [{from, last, id, first} | rest]

  defp merge([{_, until, _, _} | _] = history, {first, _, _, _} = entry, _, _)
       when first >= until,
       do: [entry | history]

  defp merge([{from, until, id, renewed} | rest], {first, _, _, _} = entry, _, observed)
       when first > observed and first < until,
       do: [entry, {from, first, id, renewed} | rest]

  defp merge(_, _, _, _), do: :invalid

  @spec lookup(t(), :inet.ip_address(), non_neg_integer()) :: {:ok, String.t()} | :unknown
  def lookup(state, ip, at) do
    case scope(state, ip, at) do
      {:lease, id} -> {:ok, id}
      _ -> :unknown
    end
  end

  @doc "An opaque grouping key for the binding or the specific gap at event time."
  @spec scope(t(), :inet.ip_address(), non_neg_integer()) :: tuple()
  def scope(state, ip, at) do
    {gap, history} = Map.get(state.addresses, ip, {nil, []})

    case Enum.find(history, fn {first, _, _, _} -> first <= at end) do
      {_, until, id, _} when at < until -> {:lease, id}
      {_, until, _, _} -> {:ip, ip, until}
      nil when is_integer(gap) and at < gap -> {:retired, ip, at}
      nil -> {:ip, ip, gap}
    end
  end

  @spec prune(t(), non_neg_integer()) :: t()
  def prune(state, now) when is_integer(now) and now >= state.clock do
    addresses =
      Enum.reduce(state.addresses, %{}, fn {ip, {gap, entries}}, acc ->
        {keep, retired} =
          Enum.split_while(entries, fn {_, last, _, _} -> last + @history_ms >= now end)

        boundary = if retired == [], do: gap, else: elem(hd(retired), 1)

        if keep == [] and boundary + @gap_ms < now,
          do: acc,
          else: Map.put(acc, ip, {boundary, keep})
      end)

    %{state | addresses: addresses, clock: now}
  end

  def prune(state, _), do: state
end
