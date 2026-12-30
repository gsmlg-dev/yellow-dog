defmodule YellowDog.Worker.Dhcp.Leases do
  @moduledoc false
  alias YellowDog.ConfigSpec.LeasePage
  alias YellowDog.Worker.{Dhcp, ServiceManager}
  alias YellowDog.Worker.Dhcp.Pool

  def fetch(server, type, opts) when type in ["dhcpv4", "dhcpv6"] do
    with {:ok, options} <- LeasePage.options(opts),
         {:ok, pid, scope, config} <- ServiceManager.dhcp_binding(server, type),
         {:ok, leases} <- Dhcp.leases(pid),
         result = page(scope, leases, config, options),
         {:ok, ^pid, ^scope, ^config} <- ServiceManager.dhcp_binding(server, type) do
      {:ok, result}
    else
      {:ok, _, _, _} -> {:error, :stale}
      {:error, _} = error -> error
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def fetch(_, _, _), do: {:error, :invalid_query}

  # Filtering, ordering and presentation run in the reader, outside the writer.
  defp page(scope, leases, config, %{"page" => page, "limit" => limit, "q" => q}) do
    prepared = Pool.prepare(config)
    now = System.system_time(:second)

    rows =
      for {ip, %{key: key, until: expiry}} <- Enum.sort(leases),
          expiry > now,
          row = %{
            "ip" => to_string(:inet.ntoa(ip)),
            "client" => Pool.client_label(key),
            "expires_at" => expiry,
            "reserved" => Pool.reserved?(prepared, key, ip)
          },
          LeasePage.matches?(row, q),
          do: row

    Map.merge(scope, %{
      "page" => page,
      "limit" => limit,
      "total" => length(rows),
      "leases" => Enum.slice(rows, (page - 1) * limit, limit)
    })
  end
end
