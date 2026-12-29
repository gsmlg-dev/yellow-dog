defmodule YellowDog.Worker.FlowAudit.Check do
  @moduledoc """
  Local read-only acceptance of a running collector. The result contains
  aggregate diagnostics and a verdict about one optional client connection.
  No DNS name, device label, endpoint, credential or response body is returned.
  """
  alias YellowDog.ConfigSpec.FlowPolicy
  alias YellowDog.Worker.FlowAudit.{AliasSync, NetFlowV9, Window}
  alias YellowDog.Worker.FlowAudit.OPNsense.AliasTable

  @gateway_ms 8_000
  @counters ~w(datagrams records dns missing_template invalid_packet unsupported_template
               future_packet stale_packet unauthorized_exporter sequence_gap window_dropped
               overload pending transport_received transport_dropped duplicate_packet capacity excluded)a

  def run(pid, options) do
    with true <- Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, probe: nil, gateway: false),
         gateway when is_boolean(gateway) <- opts[:gateway],
         {:ok, probe} <- parse(opts[:probe]) do
      {report, dir} = GenServer.call(pid, {:flow_check, probe}, 2_000)
      # Gateway I/O belongs to this operator call. It cannot hold up packet
      # handling, interfere with the policy task or trigger reconciliation.
      alias_check = if gateway, do: inspect_alias(dir, probe), else: :not_requested
      {:ok, Map.put(report, :alias, alias_check)}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp parse(nil), do: {:ok, nil}

  defp parse(%{client: client, peer: peer, domain: domain, port: port, since_ms: since} = p)
       when map_size(p) == 5 and is_binary(client) and byte_size(client) in 2..45 and
              is_integer(since) and since >= 0 and is_integer(port) and port in 1..65535 do
    with true <- FlowPolicy.valid_name?(domain) and FlowPolicy.valid_ip?(peer),
         {:ok, local} <- :inet.parse_strict_address(:binary.bin_to_list(client)),
         {:ok, remote} <- :inet.parse_strict_address(:binary.bin_to_list(peer)),
         true <- tuple_size(local) == tuple_size(remote) do
      {:ok, %{p | client: local, peer: remote}}
    else
      _ -> :invalid
    end
  end

  defp parse(_), do: :invalid

  @doc false
  def observe(state, counts, provider, probe, now) do
    config = state.service["config"]
    templates = NetFlowV9.live_templates(state.templates, now)

    %{
      captured_at_ms: now,
      collector_since_ms: state.window.since,
      ingress: ingress(state.last_datagram, counts, templates, now),
      templates: templates,
      counters: Map.new(@counters, &{&1, Map.get(counts, &1, 0)}),
      lease_source: Map.get(config, "lease_source", "disabled"),
      leases: state.source.status,
      dns: Window.dns_status(state.window, provider, now),
      response_mode: Map.get(config, "response_mode", "disabled"),
      probe: Window.probe(state.window, probe, now)
    }
  end

  defp ingress(nil, %{unauthorized_exporter: n}, _, _) when n > 0, do: :exporter_rejected
  defp ingress(nil, _, _, _), do: :no_datagrams
  defp ingress({at, _}, _, _, now) when now - at > 300_000, do: :quiet

  defp ingress({_, latest}, _, templates, _) do
    cond do
      latest.records > 0 -> :decoded
      latest[:future_packet] -> :future_packet
      latest[:stale_packet] -> :stale_packet
      latest[:invalid_packet] -> :invalid_packet
      latest[:unsupported_template] -> :unsupported_template
      latest[:missing_template] || templates == 0 -> :waiting_for_template
      true -> :waiting_for_data
    end
  end

  defp inspect_alias(dir, probe) when is_binary(dir) do
    deadline = System.monotonic_time(:millisecond) + @gateway_ms

    with {:ok, table} <- AliasTable.open(dir, deadline, fn -> true end),
         {:ok, members} <- AliasTable.members(table) do
      %{
        table: :readable,
        entries: MapSet.size(members),
        journal_present: AliasSync.pending?(dir),
        peer: membership(table, members, probe)
      }
    else
      _ -> :unavailable
    end
  catch
    _, _ -> :unavailable
  end

  defp inspect_alias(_, _), do: :unavailable

  defp membership(_, _, nil), do: :not_requested

  defp membership(table, members, %{peer: peer}) do
    ip = to_string(:inet.ntoa(peer))

    cond do
      MapSet.member?(members, ip) -> :present
      AliasTable.absent?(table, ip) -> :absent
      true -> :unknown
    end
  end
end
