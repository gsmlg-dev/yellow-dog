defmodule YellowDog.Worker.Dhcp.Identities do
  @moduledoc """
  Read-only, event-time identity projection for DNS and Flow Audit.

  A DHCP instance owns its protected ETS index and a private, generation-local
  pseudonym key. The Worker directory holds only lookup handles. A prepared
  instance stays invisible until the manager grants it permission to serve.
  Neither raw client identifiers nor tentative offers enter the projection.

  Each address retains up to eight intervals, dropping intervals that ended
  more than 40 minutes ago on its next write. The last discarded boundary
  separates earlier evidence from a later gap in DHCP coverage.
  """
  alias YellowDog.Worker.Dhcp.{Ingress, Pool}

  @retention_ms 40 * 60_000
  @per_address 8

  def attach(service, leases, clock, now \\ System.system_time(:millisecond))

  def attach(%{audit_table: directory} = service, leases, clock, now)
      when is_reference(directory) do
    family = if service["type"] == "dhcpv4", do: 4, else: 8
    index = :ets.new(:dhcp_identities, [:protected, :set, read_concurrency: true])
    writer = {index, :crypto.strong_rand_bytes(32)}
    commit(writer, %{}, leases, now)
    source = {self(), service[:dhcp_gate], clock, index, now}
    :ets.insert(directory, {{:dhcp_identities, family}, source})
    writer
  end

  def attach(_, _, _, _), do: nil

  # Called after a successful durable mutation. The pool is bounded and the
  # owner never changes scope in place. Replace all changed rows atomically.
  def commit(writer, previous, leases, now \\ System.system_time(:millisecond))
  def commit(nil, _, _, _), do: :ok
  def commit(_, same, same, _), do: :ok

  def commit({index, key}, previous, leases, now) do
    removed = for {ip, _} <- previous, not is_map_key(leases, ip), do: {ip, nil}
    changed = for {ip, lease} <- leases, previous[ip] != lease, do: {ip, lease}

    rows =
      Enum.map(removed ++ changed, fn {ip, lease} ->
        {boundary, history} = :ets.lookup_element(index, ip, 2, {nil, []})
        current = update(history, lease, key, now)

        {keep, retired} =
          Enum.split_while(current, fn {_, expiry, _} -> expiry + @retention_ms >= now end)

        {keep, older} = Enum.split(keep, @per_address)

        gap =
          case older ++ retired do
            [] -> boundary
            [{_, last, _} | _] -> last
          end

        {ip, {gap, keep}}
      end)

    :ets.insert(index, rows)
    :ok
  end

  defp update(history, nil, _, now), do: close(history, now)

  defp update(history, lease, key, now) do
    identity = :erlang.term_to_binary(Pool.identity(lease.key))
    <<tag::binary-size(8), _::binary>> = :crypto.mac(:hmac, :sha256, key, identity)
    label = "dhcp-" <> Base.encode16(tag, case: :lower)
    expiry = lease.until * 1_000

    case history do
      [{first, last, ^label} | older] when last > now ->
        [{first, expiry, label} | older]

      _ ->
        [{now, expiry, label} | close(history, now)]
    end
  end

  defp close([{first, last, label} | rest], now) when last > now,
    do: [{first, now, label} | rest]

  defp close(history, _), do: history

  @doc "Lookup only the question's actual client when diagnostics allow it."
  def lookup(table, {0, 0, 0, 0, 0, 0xFFFF, hi, lo}, now),
    do: lookup(table, {div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)}, now)

  def lookup(table, ip, now) when is_tuple(ip) and is_reference(table) do
    case subject(provider(table, tuple_size(ip)), ip, now) do
      {:lease, label} -> label
      _ -> nil
    end
  end

  def lookup(_, _, _), do: nil

  @doc "Resolve providers once per collector snapshot, never from remote workers."
  def sources(table) do
    sources = Map.new([4, 8], &{&1, provider(table, &1)})
    since = for {_, {_, _, _, _, started} = source} <- sources, authorized?(source), do: started
    {sources, Enum.max(since, fn -> nil end)}
  end

  defp provider(directory, family) do
    :ets.lookup_element(directory, {:dhcp_identities, family}, 2, nil)
  rescue
    ArgumentError -> :offline
  end

  defp authorized?({owner, gate, clock, _, _}) do
    Process.alive?(owner) and Ingress.authorized?(gate, owner) and
      abs(:erlang.time_offset(:second) - clock) <= 5
  end

  @doc "Resolve each DNS response and flow start separately, including gaps."
  def scope(sources, ip, at), do: subject(sources[tuple_size(ip)], ip, at)

  defp subject(nil, ip, _), do: {:ip, ip, nil}

  # Stopped services and times before the current projection aren't evidence
  # of continuous ownership. Avoid joining those events by address alone.
  defp subject(:offline, ip, at), do: {:retired, ip, at}

  defp subject({_, _, _, index, since} = source, ip, at) do
    if at >= since and authorized?(source), do: resolve(index, ip, at), else: {:retired, ip, at}
  end

  defp resolve(index, ip, at) do
    {gap, intervals} = :ets.lookup_element(index, ip, 2, {nil, []})

    case Enum.find(intervals, fn {first, _, _} -> first <= at end) do
      {_, until, label} when at < until -> {:lease, label}
      {_, until, _} -> {:ip, ip, until}
      nil when is_integer(gap) and at < gap -> {:retired, ip, at}
      nil -> {:ip, ip, gap}
    end
  rescue
    ArgumentError -> {:retired, ip, at}
  end
end
