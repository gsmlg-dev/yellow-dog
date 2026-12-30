defmodule YellowDog.ConfigSpec.DhcpPreflight do
  @moduledoc """
  Compare a candidate WorkerPlan (including stopped pools) with a point-in-time
  OPNsense Kea export. A clear result applies only to the supplied inventory.
  The report identifies conflicts by one-based input positions, never identities.
  """
  alias YellowDog.ConfigSpec

  @max_bytes 8_388_608
  @max_rows 8_192
  @max_age 300

  def max_bytes, do: @max_bytes

  @spec check(binary(), binary(), integer()) :: {:ok, map()} | {:error, map()}
  def check(toml, json, now) do
    with {:ok, plan} <- ConfigSpec.decode(toml),
         services = Enum.filter(plan["services"], &(&1["type"] in ~w(dhcpv4 dhcpv6))),
         {:ok, snapshot} <- inventory(json, services, now),
         {:ok, families} <- compare(services, snapshot),
         {:ok, digest} <- ConfigSpec.plan_digest(plan) do
      conflicts = Enum.sum_by(families, fn {_, report} -> report.conflicts end)

      {:ok,
       %{
         verdict: if(conflicts == 0, do: :clear, else: :conflict),
         revision: plan["revision"],
         digest: digest,
         captured_at: snapshot["captured_at"],
         families: families
       }}
    else
      {:error, errors} when is_list(errors) -> {:error, %{reason: :invalid_plan}}
      {:error, _} = error -> error
    end
  end

  defp inventory(_, [], _), do: {:error, %{reason: :no_dhcp_service}}

  defp inventory(json, services, now) when is_binary(json) and byte_size(json) <= @max_bytes do
    keys = ["captured_at" | Enum.map(services, & &1["type"])]

    with {%{"captured_at" => at} = snapshot, :ok, ""} <-
           JSON.decode(json, :ok, object_finish: &unique_object/2),
         true <- map_size(snapshot) == length(keys) and keys -- Map.keys(snapshot) == [],
         true <- is_integer(at) and is_integer(now) and at > 0 do
      if (now - at) in 0..@max_age,
        do: {:ok, snapshot},
        else: {:error, %{reason: :stale_or_future_snapshot}}
    else
      _ -> {:error, %{reason: :invalid_inventory}}
    end
  rescue
    ArgumentError -> {:error, %{reason: :invalid_inventory}}
  catch
    :duplicate_key -> {:error, %{reason: :duplicate_key}}
  end

  defp inventory(_, _, _), do: {:error, %{reason: :invalid_inventory}}

  defp unique_object(pairs, acc) do
    object = Map.new(pairs)
    if map_size(object) != length(pairs), do: throw(:duplicate_key)
    {object, acc}
  end

  defp compare(services, snapshot) do
    Enum.reduce_while(services, {:ok, %{}}, fn service, {:ok, reports} ->
      type = service["type"]
      config = service["config"]

      case family(config, snapshot[type], snapshot["captured_at"]) do
        {:ok, report} -> {:cont, {:ok, Map.put(reports, type, report)}}
        {:error, reason} -> {:halt, {:error, %{family: type, reason: reason}}}
      end
    end)
  end

  defp family(config, %{"leases" => page, "protected" => extra} = input, at)
       when map_size(input) == 2 and is_list(extra) and length(extra) <= @max_rows do
    size = tuple_size(ip(config["range_start"]))

    with {:ok, rows} <- full_grid(page),
         {:ok, leases} <- parse_rows(rows, &lease(&1, size, at), :invalid_lease),
         {:ok, protected} <- parse_rows(extra, &address(&1, size), :invalid_protected) do
      servers = [config["server_id"], config["router"] | config["dns_servers"]]

      pool = %{
        first: ip(config["range_start"]),
        last: ip(config["range_end"]),
        reserved: MapSet.new(config["reservations"], &ip(&1["ip"])),
        excluded: MapSet.new(config["excluded"], &ip/1),
        infrastructure: MapSet.new(Enum.reject(servers, &is_nil/1), &ip/1)
      }

      sources = [
        leases: leases,
        protected: protected,
        dns_servers: Enum.map(config["dns_servers"], &ip/1)
      ]

      hits =
        for {source, addresses} <- sources,
            {addr, index} <- Enum.with_index(addresses, 1),
            not match?({:expired, _}, addr),
            claim = conflict(pool, source, addr),
            do: %{source: source, row: index, claim: claim}

      {:ok, %{rows: length(rows), conflicts: length(hits), examples: Enum.take(hits, 20)}}
    end
  end

  defp family(_, _, _), do: {:error, :invalid_family_inventory}

  # A failed Kea backend can also produce a successful empty grid.
  defp full_grid(%{"current" => 1, "total" => n, "rowCount" => n, "rows" => rows} = page)
       when n in 1..@max_rows and length(rows) == n do
    case {Map.has_key?(page, "error"), Map.fetch(page, "stats")} do
      {false, :error} -> {:ok, rows}
      {false, {:ok, %{"total" => ^n}}} -> {:ok, rows}
      _ -> {:error, :incomplete_grid}
    end
  end

  defp full_grid(_), do: {:error, :incomplete_grid}

  defp parse_rows(rows, parse, reason) do
    parsed = Enum.map(rows, parse)

    addresses =
      MapSet.new(parsed, fn
        {:expired, addr} -> addr
        addr -> addr
      end)

    cond do
      :invalid in parsed -> {:error, reason}
      length(parsed) != MapSet.size(addresses) -> {:error, :duplicate_address}
      true -> {:ok, parsed}
    end
  end

  # The audit feed may omit declined, infinite and anonymous records. A
  # cutover must account for them. Keep declines until independently cleared.
  defp lease(
         %{"state" => state, "address" => text, "expire" => expiry, "valid_lifetime" => ttl} =
           row,
         size,
         at
       )
       when state in [0, 1, 2] and ttl in 1..0xFFFFFFFF and is_integer(expiry) do
    addr = address(text, size)

    cond do
      addr == :invalid or (size == 8 and row["type"] != "IA_NA") -> :invalid
      expiry <= ttl or expiry - ttl > at -> :invalid
      state == 1 or ttl == 0xFFFFFFFF -> addr
      expiry <= at -> {:expired, addr}
      state == 2 -> :invalid
      true -> addr
    end
  end

  defp lease(_, _, _), do: :invalid

  defp conflict(pool, source, addr) do
    cond do
      source == :leases and addr in pool.infrastructure -> :infrastructure
      addr in pool.reserved -> :reservation
      addr in pool.excluded -> nil
      addr >= pool.first and addr <= pool.last -> :dynamic
      true -> nil
    end
  end

  defp address(text, size) do
    case ip(text) do
      addr when tuple_size(addr) == size -> addr
      _ -> :invalid
    end
  end

  defp ip(text) when is_binary(text) and byte_size(text) in 1..45 do
    case :inet.parse_strict_address(:binary.bin_to_list(text)) do
      {:ok, addr} -> addr
      _ -> :invalid
    end
  end

  defp ip(_), do: :invalid
end
