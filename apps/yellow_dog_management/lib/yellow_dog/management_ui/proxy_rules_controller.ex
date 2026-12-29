defmodule YellowDog.ManagementUI.ProxyRulesController do
  @moduledoc "Public, read-only downloads of one published rules generation."

  use YellowDog.ManagementUI, :controller

  alias YellowDog.Management.ProxyRules, as: Settings
  alias YellowDog.ProxyRules
  alias YellowDog.ProxyRules.Telemetry
  alias YellowDog.ProxyRules.ZeroOmega.Text

  @lists %{"proxy-list" => :proxy, "direct-list" => :direct}
  @formats %{"raw" => :raw, "squid" => :squid, "clash" => :clash}
  @switchy_profiles %{"match_profile" => :match_profile, "default_profile" => :default_profile}

  plug :require_enabled

  defp require_enabled(conn, _opts) do
    if Settings.enabled?(), do: conn, else: conn |> error(:not_found) |> halt()
  end

  def show(conn, %{"list" => list, "format" => format}) do
    with {:ok, list} <- Map.fetch(@lists, list),
         {:ok, format} <- Map.fetch(@formats, format),
         {:ok, result} <- ProxyRules.get_artifact_response(list, format) do
      send_rules(
        conn,
        result,
        result.output.last_modified,
        Settings.cache_control(),
        {list, format}
      )
    else
      :error -> error(conn, :not_found)
      {:error, reason} -> error(conn, reason)
    end
  end

  def switchy(conn, _params), do: export(conn, :switchy)
  def pac(conn, _params), do: export(conn, :pac)

  defp export(conn, format) do
    with {:ok, options} <- options(format, conn.query_string),
         {:ok, result} <- ProxyRules.export_zeroomega(format, options) do
      send_rules(conn, result, result.compiled_at, "no-cache", nil)
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  # Decode pairs before building a map so repeated or encoded aliases cannot
  # silently replace another option. Spaces must use %20, not an ambiguous +.
  defp options(format, query) do
    if String.contains?(query, "+") or Regex.match?(~r/%(?![0-9a-fA-F]{2})/, query) do
      {:error, :invalid_query}
    else
      query |> URI.query_decoder() |> Enum.to_list() |> parse_options(format)
    end
  end

  defp parse_options([{"proxy", proxy}], :pac), do: {:ok, [proxy: proxy]}
  defp parse_options(_pairs, :pac), do: {:error, :invalid_query}

  defp parse_options(pairs, :switchy) do
    Enum.reduce_while(pairs, {:ok, []}, fn pair, {:ok, options} ->
      with {:ok, key, value} <- switchy_option(pair),
           false <- Keyword.has_key?(options, key) do
        {:cont, {:ok, [{key, value} | options]}}
      else
        _ -> {:halt, {:error, :invalid_query}}
      end
    end)
  end

  defp switchy_option({"mode", "binary"}), do: {:ok, :mode, :binary}
  defp switchy_option({"mode", "result"}), do: {:ok, :mode, :result}

  defp switchy_option({key, value}) do
    # A match profile is repeated on every matching rule in result mode.
    with {:ok, name} <- Map.fetch(@switchy_profiles, key),
         true <- byte_size(value) <= 256 and Text.safe_line?(value) do
      {:ok, name, value}
    end
  end

  defp send_rules(conn, %{generation: generation, output: output}, modified, cache, artifact) do
    conn =
      conn
      |> put_resp_header("etag", output.etag)
      |> put_resp_header(
        "last-modified",
        Calendar.strftime(modified, "%a, %d %b %Y %H:%M:%S GMT")
      )
      |> put_resp_header("cache-control", cache)
      |> put_resp_header("x-proxy-rules-generation", Integer.to_string(generation))

    if matches?(conn, output.etag) do
      record_hit(artifact, generation, output, :conditional_hit, 304)
      send_resp(conn, 304, "")
    else
      record_hit(artifact, generation, output, :hit, 200)

      conn
      |> put_resp_header("content-type", output.content_type)
      |> put_resp_header("content-length", Integer.to_string(output.content_length))
      |> send_resp(200, output.body)
    end
  end

  defp matches?(conn, etag) do
    accepted = ["*", etag, "W/" <> etag]

    Enum.any?(get_req_header(conn, "if-none-match"), fn value ->
      Enum.any?(String.split(value, ","), &(String.trim(&1) in accepted))
    end)
  end

  defp record_hit(nil, _generation, _output, _kind, _status), do: :ok

  defp record_hit({list, format}, generation, output, kind, status) do
    Telemetry.emit(
      [:api, :artifact, kind],
      %{artifact_size: output.content_length, generation: generation},
      %{list: list, format: format, status: status}
    )
  end

  defp error(conn, :not_found), do: plain(conn, 404, "Not Found")
  defp error(conn, :not_ready), do: plain(conn, 503, "Service Unavailable")
  defp error(conn, _invalid_options), do: plain(conn, 400, "Invalid ZeroOmega options")

  defp plain(conn, status, message) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("text/plain")
    |> send_resp(status, message)
  end
end
