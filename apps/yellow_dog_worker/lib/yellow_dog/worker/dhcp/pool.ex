defmodule YellowDog.Worker.Dhcp.Pool do
  @moduledoc """
  Pure single-link allocation. Addresses index all holds. Times are absolute
  Unix seconds supplied by the caller. Only confirmed leases and quarantines
  survive a restart.
  """
  import Bitwise

  def new(duid), do: %{duid: duid, leases: %{}, offers: %{}, declined: %{}}

  # Build indices once per normalized plan. Never enumerate the subnet.
  def prepare(%{pool: _} = config), do: config

  def prepare(config) do
    first = ip(config["range_start"])
    last = ip(config["range_end"])
    reservations = Map.new(config["reservations"] || [], &{owner(&1), ip(&1["ip"])})
    excluded = [config["server_id"], config["router"] | config["excluded"] || []]

    pool = %{
      first: first,
      last: last,
      reservations: reservations,
      reserved: Map.new(reservations, fn {key, address} -> {address, key} end),
      excluded: MapSet.new(Enum.reject(excluded, &is_nil/1), &ip/1)
    }

    Map.put(config, :pool, pool)
  end

  # Only count addresses inside the dynamic range. A client may have both
  # an active lease and a pending offer for the same address.
  def availability(state, %{pool: pool}) do
    protected = MapSet.union(pool.excluded, MapSet.new(Map.keys(pool.reserved)))
    in_range = &(&1 >= pool.first and &1 <= pool.last)
    capacity = number(pool.last) - number(pool.first) + 1 - Enum.count(protected, in_range)

    held =
      state.leases
      |> Map.merge(state.offers)
      |> Map.merge(state.declined)
      |> Enum.count(fn {addr, _} -> in_range.(addr) and not MapSet.member?(protected, addr) end)

    %{capacity: capacity, available: capacity - held}
  end

  def on_link?(config, address) do
    [network, length] = String.split(config["subnet"], "/")
    base = ip(network)
    shift = bits(base) - String.to_integer(length)

    is_tuple(address) and tuple_size(address) == tuple_size(base) and
      number(base) >>> shift == number(address) >>> shift
  end

  def prune(state, now) do
    %{
      state
      | offers: Map.reject(state.offers, fn {_, entry} -> entry.until <= now end),
        leases: Map.reject(state.leases, fn {_, entry} -> entry.until <= now end),
        declined: Map.reject(state.declined, fn {_, until} -> until <= now end)
    }
  end

  def compatible?(state, config) do
    pool = prepare(config).pool

    Enum.all?(state.leases, fn {addr, entry} -> eligible?(pool, entry.key, addr) end) and
      Enum.all?(state.declined, fn {addr, _} ->
        on_link?(config, addr) and not Map.has_key?(state.leases, addr)
      end) and
      map_size(state.leases) ==
        MapSet.size(MapSet.new(state.leases, fn {_, entry} -> identity(entry.key) end))
  end

  def offer(state, config, key, hint, xid, now) do
    state = prune(state, now)
    pool = prepare(config).pool
    addr = candidate(state, pool, key, hint)

    if available?(state, pool, key, addr) do
      entry = binding(state.offers[addr], key, xid, :offer, now + 60)
      {:ok, %{state | offers: Map.put(state.offers, addr, entry)}, addr}
    else
      {:error, :unavailable}
    end
  end

  def bind(state, config, key, requested, xid, mode, now)
      when mode in [:select, :request, :reboot, :renew, :rebind] do
    state = prune(state, now)
    pool = prepare(config).pool
    lease = find(state.leases, key)
    offer = find(state.offers, key)

    addr =
      requested || lease || offer || if(mode == :request, do: candidate(state, pool, key, nil))

    cond do
      mode in [:reboot, :renew, :rebind] and is_nil(lease) ->
        {:error, :unknown}

      is_nil(addr) ->
        {:error, :unavailable}

      lease != nil and lease != addr ->
        {:error, :conflict}

      offer != nil and offer != addr ->
        {:error, :conflict}

      mode == :select and lease == nil and not match?(%{xid: ^xid}, state.offers[offer]) ->
        {:error, :unknown}

      not available?(state, pool, key, addr) ->
        {:error, :unavailable}

      true ->
        entry = binding(state.leases[addr], key, xid, mode, now + config["lease_time"])

        {:ok,
         %{
           state
           | leases: Map.put(state.leases, addr, entry),
             offers: Map.delete(state.offers, addr)
         }, addr}
    end
  end

  defp binding(%{key: key, xid: xid, mode: mode} = old, key, xid, mode, _), do: old
  defp binding(_, key, xid, mode, until), do: %{key: key, xid: xid, mode: mode, until: until}

  def release(state, key, addr, now) do
    state = prune(state, now)
    if holds?(state.leases[addr], key), do: forget(state, addr), else: state
  end

  def decline(state, key, addr, now) do
    state = prune(state, now)

    if holds?(state.leases[addr] || state.offers[addr], key) do
      %{forget(state, addr) | declined: Map.put(state.declined, addr, now + 600)}
    else
      state
    end
  end

  def cancel(state, key, xid) do
    offers =
      Map.reject(state.offers, fn {_, entry} -> entry.xid == xid and holds?(entry, key) end)

    %{state | offers: offers}
  end

  defp forget(state, addr),
    do: %{state | leases: Map.delete(state.leases, addr), offers: Map.delete(state.offers, addr)}

  defp candidate(state, pool, key, hint) do
    find(state.leases, key) || find(state.offers, key) || pool.reservations[owner(key)] ||
      if available?(state, pool, key, hint) do
        hint
      else
        size = bits(pool.first)

        Enum.find_value(number(pool.first)..number(pool.last), fn value ->
          addr = address(value, size)
          if available?(state, pool, key, addr), do: addr
        end)
      end
  end

  defp available?(state, pool, key, addr) do
    eligible?(pool, key, addr) and not Map.has_key?(state.declined, addr) and
      free_or_owned?(state.leases[addr], key) and free_or_owned?(state.offers[addr], key)
  end

  defp eligible?(pool, key, addr) do
    owner = owner(key)

    not MapSet.member?(pool.excluded, addr) and
      case pool.reservations[owner] do
        nil -> addr >= pool.first and addr <= pool.last and not Map.has_key?(pool.reserved, addr)
        reserved -> addr == reserved
      end
  end

  defp find(entries, key),
    do: Enum.find_value(entries, fn {addr, e} -> if holds?(e, key), do: addr end)

  defp free_or_owned?(nil, _), do: true
  defp free_or_owned?(entry, key), do: holds?(entry, key)
  defp holds?(nil, _), do: false
  defp holds?(entry, key), do: identity(entry.key) == identity(key)

  # Option 61 is opaque. Reservations still match the Ethernet address.
  def identity({id, mac}) when is_binary(mac) and is_binary(id), do: {:client_id, id}
  def identity(key), do: key

  def client_label({_, mac}) when is_binary(mac) do
    for(<<octet <- mac>>, do: Base.encode16(<<octet>>, case: :lower)) |> Enum.join(":")
  end

  def client_label({duid, iaid}),
    do: Base.encode16(duid, case: :lower) <> "/" <> Integer.to_string(iaid)

  def reserved?(config, key, ip), do: prepare(config).pool.reservations[owner(key)] == ip

  defp owner(%{"mac" => mac}), do: mac |> String.replace(":", "") |> Base.decode16!(case: :mixed)
  defp owner(%{"duid" => duid, "iaid" => iaid}), do: {Base.decode16!(duid, case: :mixed), iaid}
  defp owner({_, mac}) when is_binary(mac), do: mac
  defp owner(key), do: key

  defp ip(value) do
    {:ok, address} = :inet.parse_strict_address(String.to_charlist(value))
    address
  end

  defp bits(ip) when tuple_size(ip) == 4, do: 32
  defp bits(_), do: 128

  defp number(ip) do
    width = div(bits(ip), tuple_size(ip))
    Enum.reduce(Tuple.to_list(ip), 0, fn part, n -> (n <<< width) + part end)
  end

  defp address(n, 32), do: List.to_tuple(:binary.bin_to_list(<<n::32>>))
  defp address(n, 128), do: List.to_tuple(for <<(w::16 <- <<n::128>>)>>, do: w)
end
