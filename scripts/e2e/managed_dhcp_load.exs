# From the umbrella root on Linux, with no running LAN services required:
# MIX_ENV=test mix run --no-start scripts/e2e/managed_dhcp_load.exs
# DHCP_CLIENTS=128 DHCP_BATCH=32 set the population and in-flight window per family.
defmodule ManagedDhcpLoad do
  @moduledoc """
  Exercise a managed Worker through its normal plan, UDP and lease interfaces.
  Each family multiplexes distinct identities on its single loopback client port.
  No address is configured on the host. A missing, duplicate or invalid response
  fails the run. Replays are deliberate and never mask timeouts.

  Latencies include batching and client scheduling from UDP send to receipt.
  Each rate covers one phase across both families. Set TMPDIR to choose the
  filesystem for the worker's temporary lease snapshots.
  """
  alias Abyss.Transport.UDP.Unicast
  alias DHCPv4.Message.Option, as: V4
  alias DHCPv6.Message.Option, as: V6
  alias YellowDog.Worker
  alias YellowDog.Worker.ServiceManager

  @v4 {127, 0, 0, 1}
  @v6 {0, 0, 0, 0, 0, 0, 0, 1}
  @fixture Path.expand("../../apps/yellow_dog_worker/examples/dhcp-loopback.toml", __DIR__)

  def run do
    count = setting("DHCP_CLIENTS", 128, 2..1024)
    batch = min(count, setting("DHCP_BATCH", 32, 1..64))

    {:ok, _} = Application.ensure_all_started(:abyss)
    {:ok, _} = Worker.EventLog.start_link()
    {:ok, base} = YellowDog.ConfigSpec.decode(File.read!(@fixture))
    links = %{"dhcpv4" => link(@v4), "dhcpv6" => link(@v6)}
    services = Enum.map(base["services"], &configure(&1, links, count))
    plan = %{base | "services" => services}

    dir =
      Path.join(System.tmp_dir!(), "dhcp-load-" <> Base.encode16(:crypto.strong_rand_bytes(12)))

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)

    try do
      {:ok, manager} =
        ServiceManager.start_link(worker_id: plan["worker_id"], source: nil, data_dir: dir)

      try do
        {:ok, :committed} = Worker.submit_plan(plan, manager)
        exercise(manager, links, count, batch)
      after
        GenServer.stop(manager)
      end
    after
      for {_, link} <- links, do: Unicast.close(link.socket)
      File.rm_rf!(dir)
    end
  end

  defp setting(key, default, range) do
    n = String.to_integer(System.get_env(key, Integer.to_string(default)))
    if n not in range, do: raise("#{key} must be in #{inspect(range)}")
    n
  end

  defp link(ip) do
    options = [ip: ip, reuseaddr: false, reuseport: false]
    {:ok, client} = Unicast.open(0, options)
    {:ok, {^ip, client_port}} = Unicast.sockname(client)
    {:ok, reserve} = Unicast.open(0, options)
    {:ok, {^ip, port}} = Unicast.sockname(reserve)
    :ok = Unicast.close(reserve)
    true = client_port >= 1024 and port >= 1024
    %{ip: ip, socket: client, port: port, client_port: client_port}
  end

  # Exactly N usable addresses, including one reservation outside the range.
  defp configure(%{"type" => type, "config" => config} = service, links, count) do
    link = Map.fetch!(links, type)
    true = config["interface"] == "lo" and config["listen_address"] == text(link.ip)
    subnet = if type == "dhcpv4", do: "192.168.0.0/16", else: "fd00:1::/64"
    first = address(type, 1)

    settings =
      Map.merge(config, %{
        "port" => link.port,
        "client_port" => link.client_port,
        "subnet" => subnet,
        "range_start" => first,
        "range_end" => address(type, count),
        "excluded" => [first]
      })

    %{service | "config" => settings}
  end

  defp address("dhcpv4", n), do: text({192, 168, 2 + div(n, 256), rem(n, 256)})
  defp address("dhcpv6", n), do: text({0xFD00, 1, 0, 0, 0, 0, 0, 256 + n})
  defp reserved("dhcpv4"), do: "192.168.1.50"
  defp reserved("dhcpv6"), do: "fd00:1::50"
  defp text(ip), do: to_string(:inet.ntoa(ip))
  defp clock, do: System.monotonic_time(:microsecond)

  defp exercise(manager, links, count, batch) do
    emit(%{
      phase: :settings,
      clients_per_family: count,
      batch_per_family: batch,
      schedulers: System.schedulers_online(),
      elixir: System.version(),
      otp: System.otp_release()
    })

    batches = Enum.chunk_every(1..count, batch)
    offers = phase(:discover, links, batches, %{})
    counters(manager, 0, count)
    phase(:request, links, batches, offers)
    counters(manager, count, 0)
    leases = snapshot(manager, offers, count)

    # Cross a whole-second lease clock boundary to distinguish retransmission
    # from a new binding even when the benchmark finishes in milliseconds.
    Process.sleep(1_010)
    exhausted(links, count + 1)
    phase(:replay, links, batches, offers)
    ^leases = snapshot(manager, offers, count)

    # IPv4 uses INIT-REBOOT because the assigned LAN IP is not bound to lo.
    phase(:reboot4_renew6, links, batches, offers)
    renewed = snapshot(manager, offers, count)
    true = Enum.all?(leases, fn {key, expiry} -> Map.fetch!(renewed, key) > expiry end)
    counters(manager, count, 0)

    emit(%{
      phase: :verified,
      leases: map_size(renewed),
      measured_exchanges: 8 * count,
      exhausted_pools: 2
    })
  end

  # Extra probes are outside the timed phases. The subsequent replay also
  # rejects any late offer to this unrecognised client.
  defp exhausted(links, id) do
    for {type, link} <- links do
      :ok = Unicast.send(link.socket, link.ip, link.port, request(type, :discover, id, nil))
    end

    {:error, :timeout} = Unicast.recv(links["dhcpv4"].socket, 0, 200)
    %{socket: socket, port: port} = links["dhcpv6"]
    {:ok, {@v6, ^port, packet}} = Unicast.recv(socket, 0, 5_000)

    {:ok, %{msg_type: 2, transaction_id: <<1, ^id::16>>} = msg} =
      DHCPv6.Message.from_iodata(packet)

    client = duid(id)

    %{1 => ^client, 3 => <<^id::32, 0::64, 13::16, 2::16, 2::16>>} =
      Map.new(msg.options, &{&1.option_code, &1.option_data})
  end

  defp counters(manager, leases, offers) do
    %{ready: true, services: services} = Worker.status(manager)

    for id <- ~w(lan4 lan6) do
      %{ready: true, active: %{leases: ^leases, offers: ^offers, declined: 0}} = services[id]
    end
  end

  defp phase(stage, links, batches, offers) do
    {:ok, supervisor} = Task.Supervisor.start_link()
    start = clock()

    results =
      supervisor
      |> Task.Supervisor.async_stream_nolink(
        links,
        fn {type, link} ->
          rows = Enum.flat_map(batches, &exchange(type, link, stage, &1, offers[type]))
          {:error, :timeout} = Unicast.recv(link.socket, 0, 0)

          {type, Map.new(rows, fn {id, result, _} -> {id, result} end),
           Enum.map(rows, &elem(&1, 2))}
        end,
        timeout: 120_000,
        max_concurrency: 2,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, reason} -> raise "#{stage} failed: #{inspect(reason)}"
      end)

    elapsed = clock() - start
    Supervisor.stop(supervisor)

    for {type, _, samples} <- results do
      sorted = Enum.sort(samples)

      emit(%{
        phase: stage,
        family: type,
        replies: length(sorted),
        p50_ms: percentile(sorted, 50),
        p95_ms: percentile(sorted, 95),
        p99_ms: percentile(sorted, 99),
        max_ms: List.last(sorted) / 1000
      })
    end

    total = Enum.sum_by(results, fn {_, _, samples} -> length(samples) end)

    emit(%{
      phase: stage,
      elapsed_ms: elapsed / 1000,
      exchanges_per_s: round(total * 1_000_000 / elapsed)
    })

    Map.new(results, fn {type, values, _} -> {type, values} end)
  end

  defp percentile(sorted, n), do: Enum.at(sorted, ceil(length(sorted) * n / 100) - 1) / 1000
  defp emit(data), do: IO.puts(Jason.encode!(data))

  defp exchange(type, %{ip: ip, port: port, socket: socket}, stage, ids, offers) do
    pending =
      Map.new(ids, fn id ->
        packet = request(type, stage, id, offers[id])
        start = clock()
        :ok = Unicast.send(socket, ip, port, packet)
        {id, start}
      end)

    {rows, empty} =
      Enum.map_reduce(ids, pending, fn _, remaining ->
        packet =
          case Unicast.recv(socket, 0, 5_000) do
            {:ok, {^ip, ^port, data}} ->
              data

            {:error, reason} ->
              raise "#{type} #{stage} #{reason}, pending: #{inspect(Map.keys(remaining))}"
          end

        finish = clock()
        {id, result} = decode(type, stage, packet)
        {start, rest} = Map.pop!(remaining, id)

        if stage != :discover and result != offers[id],
          do: raise("lease changed for #{type} client #{id}")

        {{id, result, finish - start}, rest}
      end)

    true = map_size(empty) == 0
    rows
  end

  defp request("dhcpv4", stage, id, offer) do
    options =
      case stage do
        :discover ->
          [V4.new(53, 1, <<1>>)]

        _ ->
          server = if stage == :reboot4_renew6, do: [], else: [V4.new(54, 4, <<127, 0, 0, 1>>)]
          [V4.new(53, 1, <<3>>), V4.new(50, 4, DHCPv4.IpUtil.ip_to_binary(offer.ip)) | server]
      end

    DHCP.Parameter.to_iodata(%{
      DHCPv4.Message.new()
      | op: 1,
        htype: 1,
        hlen: 6,
        xid: xid(stage, id),
        chaddr: <<2, 0, id::32, 0::80>>,
        options: options
    })
  end

  defp request("dhcpv6", stage, id, offer) do
    {server, addresses} =
      if offer do
        {[V6.new(2, offer.server)], [DHCPv6.Direct.iaaddr(offer.ip, 0, 0)]}
      else
        {[], []}
      end

    type =
      case stage do
        :discover -> 1
        :reboot4_renew6 -> 5
        _ -> 3
      end

    DHCPv6.Message.to_iodata(%DHCPv6.Message{
      msg_type: type,
      transaction_id: <<type, id::16>>,
      options: [V6.new(1, duid(id)), DHCPv6.Direct.ia_na(id, 0, 0, addresses) | server]
    })
  end

  defp xid(:reboot4_renew6, id), do: id + 65_536
  defp xid(_, id), do: id
  defp duid(id), do: <<3::16, 1::16, 2, 0, id::32>>

  defp decode("dhcpv4", stage, packet) do
    {:ok, %{op: 2, chaddr: <<2, 0, id::32, 0::80>>} = msg} = DHCPv4.Message.decode(packet)
    true = msg.xid == xid(stage, id)
    response = if stage == :discover, do: 2, else: 5

    %{53 => <<^response>>, 54 => <<127, 0, 0, 1>>, 51 => <<valid::32>>} =
      Map.new(msg.options, &{&1.type, &1.value})

    true = valid in 1..3600
    {id, %{ip: msg.yiaddr}}
  end

  defp decode("dhcpv6", stage, packet) do
    response = if stage == :discover, do: 2, else: 7

    {:ok, %{msg_type: ^response, transaction_id: <<type, id::16>>} = msg} =
      DHCPv6.Message.from_iodata(packet)

    true = type == %{discover: 1, request: 3, replay: 3, reboot4_renew6: 5}[stage]

    %{
      1 => client,
      2 => server,
      3 => <<^id::32, _::64, 5::16, 24::16, ip::128, pref::32, valid::32>>
    } =
      Map.new(msg.options, &{&1.option_code, &1.option_data})

    true = client == duid(id) and valid in 1..3600 and pref <= valid
    {id, %{ip: DHCPv6.IpUtil.int_to_ip6(ip), server: server}}
  end

  defp snapshot(manager, offers, count) do
    for {type, clients} <- offers, reduce: %{} do
      all ->
        expected = MapSet.new(2..count, &address(type, &1)) |> MapSet.put(reserved(type))
        true = text(clients[1].ip) == reserved(type)
        true = MapSet.new(clients, fn {_, c} -> text(c.ip) end) == expected

        rows =
          for page <- 1..ceil(count / 100), reduce: [] do
            rows ->
              {:ok, %{"total" => ^count, "leases" => items}} =
                Worker.dhcp_leases(type, %{"page" => page, "limit" => 100}, manager)

              items ++ rows
          end

        ^count = length(rows)
        by_ip = Map.new(rows, &{&1["ip"], &1})

        Enum.reduce(clients, all, fn {id, offer}, acc ->
          row = Map.fetch!(by_ip, text(offer.ip))
          true = row["client"] == label(type, id) and row["reserved"] == (id == 1)
          Map.put(acc, {type, id}, row["expires_at"])
        end)
    end
  end

  defp label("dhcpv4", id) do
    for(<<(octet <- <<2, 0, id::32>>)>>, do: Base.encode16(<<octet>>, case: :lower))
    |> Enum.join(":")
  end

  defp label("dhcpv6", id),
    do: Base.encode16(duid(id), case: :lower) <> "/" <> Integer.to_string(id)
end

ManagedDhcpLoad.run()
