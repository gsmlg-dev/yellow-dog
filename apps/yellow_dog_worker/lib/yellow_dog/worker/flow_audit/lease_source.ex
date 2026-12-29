defmodule YellowDog.Worker.FlowAudit.LeaseSource do
  @moduledoc """
  Read-only DHCP input. A plan can select the source but cannot supply its
  path, URL or credentials. Local producers must publish complete snapshots
  atomically. Network reads run outside the collector and share the same
  all-or-nothing, event-time lease index as the local import. The native
  source uses the same Worker's live DHCP projection at snapshot time.
  """
  alias YellowDog.Worker.FlowAudit.{OPNsense, Window}

  @filename "flow-audit-leases.json"
  @max_bytes 524_288
  @max_rows 1_024

  def new(%{"lease_source" => "native"}, _),
    do: %{file: nil, status: :unavailable, native: true, ready_since: nil}

  def new(%{"lease_source" => "local"}, dir) when is_binary(dir),
    do: %{file: Path.join(dir, @filename), status: :unavailable, digest: nil}

  def new(%{"lease_source" => "opnsense", "networks" => networks}, dir)
      when is_binary(dir) do
    %{file: nil, status: :unavailable, digest: nil, gateway: {dir, networks}, ready_since: nil}
  end

  def new(%{"lease_source" => source}, _) when source in ~w(local opnsense),
    do: %{file: nil, status: :unavailable, digest: nil}

  def new(_, _), do: %{file: nil, status: :disabled, digest: nil}

  def fetch({dir, networks}) do
    OPNsense.fetch(dir, networks)
  catch
    _, _ -> :unavailable
  end

  def complete(source, window, now, {:ok, rows}) when is_list(rows) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows))

    case install(source, window, now, digest, rows) do
      {%{status: :ready} = next, w} ->
        {%{next | ready_since: source.ready_since || now}, w}

      _ ->
        complete(source, window, now, :invalid)
    end
  end

  def complete(source, window, _, status) when status in [:invalid, :unavailable],
    do: {%{source | status: status, ready_since: nil}, window}

  def refresh(%{file: nil} = source, window, _), do: {source, window}

  def refresh(source, window, now) do
    case read(source.file) do
      {:ok, body} -> apply_snapshot(source, window, now, body)
      status -> {%{source | status: status}, window}
    end
  end

  defp read(path) do
    with {:ok, %{type: :regular, size: size}} when size in 1..@max_bytes <- File.lstat(path),
         {:ok, io} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        case :file.read(io, @max_bytes + 1) do
          {:ok, data} when byte_size(data) == size -> {:ok, data}
          {:error, _} -> :unavailable
          _ -> :invalid
        end
      after
        :file.close(io)
      end
    else
      {:error, _} -> :unavailable
      _ -> :invalid
    end
  end

  # Never advance the lease history watermark merely because a poll ran.
  # Validation failures retain the last good bindings with their original TTL.
  defp apply_snapshot(source, window, now, body) do
    digest = :crypto.hash(:sha256, body)

    if source.digest == digest do
      {%{source | status: :ready}, window}
    else
      with {:ok, json} <- Jason.decode(body),
           {:ok, rows} <- normalize(json) do
        install(source, window, now, digest, rows)
      else
        _ -> {%{source | status: :invalid}, window}
      end
    end
  end

  defp install(%{digest: digest} = source, window, _, digest, _),
    do: {%{source | status: :ready}, window}

  defp install(source, window, now, digest, rows) do
    case Window.replace_leases(window, rows, now) do
      {:ok, next} -> {%{source | status: :ready, digest: digest}, next}
      _ -> {%{source | status: :invalid}, window}
    end
  end

  # Accept a strict normalized list, a Kea lease[46]-get-all reply or
  # one reply per family. A failed or paged response is not a full snapshot.
  defp normalize(%{"result" => _} = reply), do: normalize([reply])

  defp normalize([%{"result" => _} | _] = replies) when length(replies) in 1..2 do
    Enum.reduce_while(replies, {:ok, []}, fn
      %{"result" => 0, "arguments" => %{"leases" => rows} = args}, {:ok, acc}
      when map_size(args) == 1 and is_list(rows) and length(rows) + length(acc) <= @max_rows ->
        case kea_rows(rows, acc) do
          {:ok, result} -> {:cont, {:ok, result}}
          _ -> {:halt, :invalid}
        end

      %{"result" => 3, "arguments" => %{"leases" => []} = args}, acc when map_size(args) == 1 ->
        {:cont, acc}

      _, _ ->
        {:halt, :invalid}
    end)
  end

  defp normalize(rows) when is_list(rows) and length(rows) <= @max_rows, do: {:ok, rows}
  defp normalize(_), do: :invalid

  defp kea_rows(rows, acc) do
    Enum.reduce_while(rows, {:ok, acc}, fn
      %{"state" => state}, acc when is_integer(state) and state > 0 ->
        {:cont, acc}

      %{"type" => "IA_PD"}, acc ->
        {:cont, acc}

      %{"ip-address" => ip, "state" => 0, "cltt" => start, "valid-lft" => ttl} = row, {:ok, acc}
      when is_integer(start) and start >= 0 and is_integer(ttl) and ttl > 0 ->
        case row["hw-address"] do
          mac when mac in [nil, ""] ->
            # Do not derive a MAC from an IPv6 DUID or use a hostname as identity.
            {:cont, {:ok, acc}}

          mac ->
            lease = %{
              "ip" => ip,
              "mac" => mac,
              "starts_at_ms" => start * 1_000,
              "expires_at_ms" => (start + ttl) * 1_000
            }

            {:cont, {:ok, [lease | acc]}}
        end

      _, _ ->
        {:halt, :invalid}
    end)
  end
end
