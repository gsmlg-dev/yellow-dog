defmodule YellowDog.Worker.FlowAudit.OPNsense.AliasTable do
  @moduledoc false
  alias YellowDog.Worker.FlowAudit.OPNsense.{HTTPS, Settings}

  @derive {Inspect, only: [:name]}
  defstruct [:url, :auth, :ca_file, :deadline, :name, :scope, :current?]

  @alias_name ~r/\A(?:[A-Za-z][A-Za-z0-9_]{0,30}|_[A-Za-z0-9][A-Za-z0-9_]{0,29})\z/
  @uuid ~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

  # alias_util also accepts static aliases, where writes change the firewall
  # configuration. Check the exact external alias, UUID and live PF table first.
  def open(dir, deadline, current?) do
    with {:ok, %{"alias" => name} = config} <-
           Settings.read(Path.join(dir, "flow-audit-alias.json")),
         [] <- Map.keys(config) -- ~w(url key secret alias ca_file),
         true <- is_binary(name) and Regex.match?(@alias_name, name),
         {:ok, url, auth} <- Settings.credentials(config),
         table = %__MODULE__{
           url: url,
           auth: auth,
           ca_file: config["ca_file"],
           deadline: deadline,
           current?: current?,
           name: name
         },
         {:ok, %{"uuid" => uuid}} <- request(table, "alias/get_alias_u_u_i_d/" <> name),
         true <- is_binary(uuid) and Regex.match?(@uuid, uuid),
         {:ok, %{"alias" => %{"enabled" => "1", "name" => ^name, "type" => types}}} <-
           request(table, "alias/get_item/" <> uuid),
         true <- external?(types),
         {:ok, names} when is_list(names) <- request(table, "alias_util/aliases"),
         true <- name in names do
      scope = [String.downcase(url.host), url.port, name, String.downcase(uuid)]
      digest = :crypto.hash(:sha256, Jason.encode!(scope)) |> Base.encode16(case: :lower)
      {:ok, %{table | scope: digest}}
    else
      _ -> :error
    end
  end

  defp external?(types) when is_map(types) do
    selected = for {type, %{"selected" => 1}} <- types, do: type
    selected == ["external"]
  end

  defp external?(_), do: false

  def members(table) do
    with {:ok, %{"current" => 1, "total" => n, "rowCount" => n, "rows" => rows}}
         when is_integer(n) and n in 0..4096 and length(rows) == n <-
           request(table, "alias_util/list/" <> table.name) do
      Enum.reduce_while(rows, {:ok, MapSet.new()}, fn row, {:ok, set} ->
        with %{"ip" => raw} when is_binary(raw) and byte_size(raw) <= 49 <- row,
             [ip | mask] <- String.split(raw, "/", parts: 2),
             {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(ip)),
             true <- mask == [] or {tuple_size(addr), mask} in [{4, ["32"]}, {8, ["128"]}] do
          {:cont, {:ok, MapSet.put(set, to_string(:inet.ntoa(addr)))}}
        else
          _ -> {:halt, :error}
        end
      end)
    else
      _ -> :error
    end
  end

  # A backend error can produce an apparently empty list. Verify absence
  # independently before claiming an entry or releasing a cleanup obligation.
  def absent?(table, ip) do
    case request(table, "alias_util/find_references", %{"ip" => ip}) do
      {:ok, %{"status" => "ok", "matches" => matches}} when is_list(matches) ->
        Enum.all?(matches, &is_binary/1) and table.name not in matches

      _ ->
        false
    end
  end

  def change(table, operation, ip) when operation in [:add, :delete] do
    path = "alias_util/#{operation}/#{table.name}"

    case request(table, path, %{"address" => ip}) do
      {:ok, %{"status" => "done"}} -> :ok
      _ -> :error
    end
  end

  defp request(table, path, payload \\ nil) do
    url = %{table.url | path: "/api/firewall/" <> path}
    method = if payload, do: :post, else: :get
    body = if payload, do: Jason.encode!(payload)

    with {:ok, response} <-
           HTTPS.request(
             method,
             url,
             table.auth,
             table.ca_file,
             table.deadline,
             body,
             table.current?
           ),
         do: Jason.decode(response)
  catch
    _, _ -> :error
  end
end
