defmodule YellowDog.Worker.FlowAudit.OPNsense do
  @moduledoc """
  One read-only Kea refresh. Call from the collector's isolated fetch process.
  Only the local Worker operator supplies the HTTPS origin and credentials.
  Return one complete set across the selected families, or no update at all.
  """
  alias YellowDog.Worker.Dns.Acl
  alias YellowDog.Worker.FlowAudit.Leases
  alias YellowDog.Worker.FlowAudit.OPNsense.{HTTPS, Settings}

  @file_name "flow-audit-opnsense.json"
  @timeout_ms 8_000

  @spec fetch(String.t(), [String.t()]) :: {:ok, [map()]} | :unavailable | :invalid
  def fetch(dir, networks) when is_binary(dir) and is_list(networks) do
    deadline = System.monotonic_time(:millisecond) + @timeout_ms

    with {:ok, local} <- Acl.compile(networks),
         {:ok, config} <- Settings.read(Path.join(dir, @file_name)),
         {:ok, origin, auth, families} <- validate(config, local),
         {:ok, rows} <- search(families, origin, auth, config["ca_file"], deadline),
         {:ok, leases} <- normalize(rows, local, System.system_time(:second)) do
      {:ok, leases}
    else
      :unavailable -> :unavailable
      _ -> :invalid
    end
  rescue
    # Never return exception data, raw API responses, or credentials.
    _ -> :invalid
  catch
    :exit, _ -> :unavailable
  end

  def fetch(_, _), do: :invalid

  defp validate(config, local) when is_map(config) do
    monitored = local.rules |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    families = Map.get(config, "families", monitored)

    with [] <- Map.keys(config) -- ~w(url key secret ca_file families),
         true <- families in [[4], [6], [4, 6], [6, 4]] and families -- monitored == [],
         {:ok, uri, auth} <- Settings.credentials(config) do
      {:ok, uri, auth, families}
    end
  end

  defp validate(_, _), do: :invalid

  defp search(families, origin, auth, ca_file, deadline) do
    Enum.reduce_while(families, {:ok, []}, fn family, {:ok, acc} ->
      url = %{origin | path: "/api/kea/leases#{family}/search"}

      with {:ok, body} <- HTTPS.post(url, auth, ca_file, deadline),
           {:ok, result} <- Jason.decode(body),
           {:ok, rows} <- full_page(result) do
        {:cont, {:ok, [{family, rows} | acc]}}
      else
        :unavailable -> {:halt, :unavailable}
        _ -> {:halt, :invalid}
      end
    end)
  end

  # LeasesController also emits an empty grid when its backend fails. An
  # ambiguous zero must not revoke all active bindings, even on HTTP 200.
  defp full_page(%{"current" => 1, "total" => 0, "rowCount" => 0, "rows" => []}),
    do: :unavailable

  defp full_page(%{"current" => 1, "total" => n, "rowCount" => n, "rows" => rows} = page)
       when is_integer(n) and n > 0 and length(rows) == n do
    case Map.fetch(page, "stats") do
      {:ok, %{"total" => ^n}} -> {:ok, rows}
      :error -> {:ok, rows}
      _ -> :invalid
    end
  end

  defp full_page(_), do: :invalid

  defp normalize(pages, local, now) do
    leases =
      for {family, rows} <- pages,
          row <- rows,
          lease = normalize_row(row, family, local, now),
          lease != :skip,
          do: lease

    # Reuse the same address, MAC, duplicate and lifetime constraints as
    # the local feed. Only the collector can reconcile with the live index.
    with {:ok, _} <- Leases.replace(Leases.new(), leases, local, now * 1_000) do
      {:ok, leases}
    end
  end

  # OPNsense get_kea_leases.py exposes expire = cltt + valid_lifetime in
  # seconds. A missing cltt is exported as zero, never a usable start.
  defp normalize_row(
         %{
           "state" => state,
           "address" => ip,
           "hwaddr" => mac,
           "expire" => expiry,
           "valid_lifetime" => ttl
         } = row,
         family,
         local,
         now
       )
       when is_integer(state) and state >= 0 and is_binary(ip) and byte_size(ip) in 1..45 and
              is_binary(mac) and
              is_integer(expiry) and expiry >= 0 and is_integer(ttl) and ttl in 0..4_294_967_295 do
    with {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(ip)),
         true <- {family, tuple_size(addr)} in [{4, 4}, {6, 8}] do
      cond do
        state != 0 or (family == 6 and row["type"] == "IA_PD") ->
          :skip

        mac == "" or ttl in [0, 4_294_967_295] or expiry <= now ->
          :skip

        not Acl.allowed?(local, addr) ->
          :skip

        expiry <= ttl ->
          :invalid

        true ->
          %{
            "ip" => ip,
            "mac" => mac,
            "starts_at_ms" => (expiry - ttl) * 1_000,
            "expires_at_ms" => expiry * 1_000
          }
      end
    else
      _ -> :invalid
    end
  end

  defp normalize_row(_, _, _, _), do: :invalid
end
