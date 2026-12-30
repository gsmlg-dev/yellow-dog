defmodule YellowDog.Worker.Dhcp.Store do
  @moduledoc """
  One bounded snapshot per Worker and address family, independent of plan
  revisions and service names. The runtime is its only writer. A marker outside
  the family directory distinguishes storage loss from first startup.
  """
  alias YellowDog.Worker.Dhcp.Pool
  alias YellowDog.Worker.FileOps

  @max_size 8 * 1024 * 1024
  @max_entries 8192

  def open(root, type, config, now) when type in ["dhcpv4", "dhcpv6"] do
    dir = Path.join(root, type)
    path = Path.join(dir, "leases.v1")
    marker = dir <> ".initialized"

    with :ok <- initialize(dir, marker, type, now),
         {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_size <- File.lstat(path),
         {:ok, data} <- File.read(path),
         {:ok, written, state} <- decode(data, type),
         :ok <- if(now < written, do: :clock_rollback, else: :ok),
         active = Pool.prune(state, now),
         true <- Pool.compatible?(active, config),
         :ok <- sync_directory(dir),
         :ok <- mark_initialized(marker) do
      {:ok, path, active}
    else
      :clock_rollback -> {:error, :dhcp_clock_rollback}
      false -> {:error, :incompatible_dhcp_pool}
      _ -> {:error, :invalid_dhcp_store}
    end
  end

  defp initialize(dir, marker, type, now) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:error, :enoent} ->
        staging = temporary(dir)

        with {:error, :enoent} <- File.lstat(marker),
             :ok <- File.mkdir(staging),
             :ok <- save(Path.join(staging, "leases.v1"), Pool.new(duid(type)), now),
             :ok <- File.rename(staging, dir) do
          sync_directory(Path.dirname(dir))
        end

      _ ->
        {:error, :invalid_directory}
    end
  end

  # Existing stores are adopted only after validating their snapshot. The
  # writer cannot authorize replies until both the directory and the marker
  # are durable. Retry the parent sync even if a previous attempt left a file.
  defp mark_initialized(marker) do
    case File.lstat(marker) do
      {:ok, %File.Stat{type: :regular, size: 0}} ->
        sync_directory(Path.dirname(marker))

      {:error, :enoent} ->
        with :ok <- FileOps.write_private_synced(marker, <<>>) do
          sync_directory(Path.dirname(marker))
        end

      _ ->
        {:error, :invalid_marker}
    end
  end

  defp duid("dhcpv4"), do: nil

  defp duid("dhcpv6") do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<4::16, a::48, 4::4, b::12, 2::2, c::62>>
  end

  def commit(
        _path,
        %{leases: leases, declined: declined},
        %{leases: leases, declined: declined},
        _now
      ),
      do: :ok

  def commit(path, _old, next, now), do: save(path, next, now)

  defp save(path, state, now) do
    data = :erlang.term_to_binary({now, state.duid, state.leases, state.declined})
    bytes = <<"YD", 1, :crypto.hash(:sha256, data)::binary, data::binary>>
    tmp = temporary(path)

    with true <- map_size(state.leases) + map_size(state.declined) <= @max_entries,
         true <- byte_size(bytes) <= @max_size,
         :ok <- FileOps.write_private_synced(tmp, bytes),
         :ok <- FileOps.rename(tmp, path),
         :ok <- sync_directory(Path.dirname(path)),
         {:ok, ^bytes} <- FileOps.read(path) do
      :ok
    else
      _ ->
        File.rm(tmp)
        {:error, :dhcp_commit_failed}
    end
  end

  # The temporary file is fsynced before rename. Only its containing
  # directory needs an fsync for the new entry. A filesystem-wide sync per
  # grant would wait for unrelated writers on the same volume.
  defp sync_directory(dir) do
    with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]) do
      result = :file.sync(fd)
      closed = :file.close(fd)
      if result == :ok, do: closed, else: result
    end
  end

  defp temporary(path),
    do: path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp decode(<<"YD", 1, digest::binary-size(32), 131, 104, 4, rest::binary>>, type) do
    # Accept only the uncompressed four-tuple emitted above. Never load
    # external atoms, trailing terms or a compressed expansion from disk.
    data = <<131, 104, 4, rest::binary>>

    with ^digest <- :crypto.hash(:sha256, data),
         {{written, duid, leases, declined}, used}
         when used == byte_size(data) and is_integer(written) and written >= 0 <-
           :erlang.binary_to_term(data, [:safe, :used]),
         true <- valid_duid?(duid, type),
         true <-
           is_map(leases) and is_map(declined) and
             map_size(leases) + map_size(declined) <= @max_entries,
         true <-
           Enum.all?(leases, fn {ip, entry} -> address?(ip, type) and valid?(entry, type) end),
         true <-
           Enum.all?(declined, fn {ip, until} ->
             address?(ip, type) and is_integer(until) and until > 0 and
               not Map.has_key?(leases, ip)
           end) do
      {:ok, written, %{Pool.new(duid) | leases: leases, declined: declined}}
    else
      _ -> :invalid
    end
  rescue
    ArgumentError -> :invalid
  end

  defp decode(_, _), do: :invalid

  defp valid_duid?(nil, "dhcpv4"), do: true
  defp valid_duid?(<<4::16, _::128>>, "dhcpv6"), do: true
  defp valid_duid?(_, _), do: false

  defp address?(ip, "dhcpv4"), do: :inet.is_ipv4_address(ip)
  defp address?(ip, "dhcpv6"), do: :inet.is_ipv6_address(ip)

  defp valid?(%{key: {id, mac}, until: t, mode: mode, xid: xid} = entry, "dhcpv4") do
    map_size(entry) == 4 and is_integer(t) and t > 0 and
      mode in [:select, :reboot, :renew, :rebind] and
      xid in 0..0xFFFFFFFF and is_binary(mac) and byte_size(mac) == 6 and
      (is_nil(id) or (is_binary(id) and byte_size(id) in 2..255))
  end

  defp valid?(%{key: {duid, iaid}, until: t, mode: mode, xid: xid} = entry, "dhcpv6") do
    map_size(entry) == 4 and is_integer(t) and t > 0 and mode in [:request, :renew, :rebind] and
      is_binary(xid) and byte_size(xid) == 3 and is_binary(duid) and byte_size(duid) in 3..130 and
      iaid in 0..0xFFFFFFFF
  end

  defp valid?(_, _), do: false
end
