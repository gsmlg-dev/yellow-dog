defmodule YellowDog.ConfigSpec.LeasePage do
  @moduledoc """
  Bounded on-demand lease queries. The plan and heartbeat never contain rows.
  A response is only meaningful for the requested Worker, service and revision.
  """

  def options(opts) when is_map(opts) do
    page = Map.get(opts, "page", 1)
    limit = Map.get(opts, "limit", 50)
    q = Map.get(opts, "q", "")

    if Map.keys(opts) -- ~w(page limit q) == [] and page in 1..8192 and limit in 1..100 and
         is_binary(q) and byte_size(q) <= 128 and String.valid?(q) do
      {:ok, %{"page" => page, "limit" => limit, "q" => String.downcase(String.trim(q))}}
    else
      {:error, :invalid_query}
    end
  end

  def options(_), do: {:error, :invalid_query}

  def matches?(row, query),
    do: String.contains?(row["ip"], query) or String.contains?(row["client"], query)

  def valid?(page, scope, options) when is_map(page) do
    with %{"page" => number, "limit" => limit, "q" => query} <- options,
         %{"total" => total, "leases" => rows, "page" => ^number, "limit" => ^limit} <- page,
         true <- map_size(page) == 8 and Map.take(page, Map.keys(scope)) == scope,
         true <-
           total in 0..8192 and is_list(rows) and
             length(rows) == min(limit, max(total - (number - 1) * limit, 0)),
         true <- Enum.all?(rows, &(valid_row?(&1, scope["type"]) and matches?(&1, query))) do
      Enum.uniq_by(rows, & &1["ip"]) == rows
    else
      _ -> false
    end
  end

  def valid?(_, _, _), do: false

  defp valid_row?(
         %{"ip" => ip, "client" => client, "expires_at" => expiry, "reserved" => reserved} = row,
         type
       )
       when map_size(row) == 4 and is_binary(ip) and byte_size(ip) <= 45 and is_binary(client) and
              byte_size(client) <= 271 and is_boolean(reserved) and expiry in 1..253_402_300_799 do
    with true <- String.valid?(ip) and String.valid?(client),
         {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(ip)),
         ^ip <- to_string(:inet.ntoa(addr)) do
      case type do
        "dhcpv4" ->
          tuple_size(addr) == 4 and Regex.match?(~r/\A(?:[a-f0-9]{2}:){5}[a-f0-9]{2}\z/, client)

        "dhcpv6" ->
          tuple_size(addr) == 8 and valid_v6?(client)

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  defp valid_row?(_, _), do: false

  defp valid_v6?(client) do
    case Regex.run(~r/\A(?:[a-f0-9]{2}){3,130}\/(0|[1-9][0-9]{0,9})\z/, client) do
      [_, id] -> String.to_integer(id) <= 0xFFFFFFFF
      _ -> false
    end
  end
end
