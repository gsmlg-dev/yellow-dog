defmodule YellowDog.ConfigSpec.Dhcp do
  @moduledoc false

  import YellowDog.ConfigSpec.Validation

  @max_addresses 4_096
  @required ~w(interface server_id subnet range_start range_end dns_servers lease_time)
  @optional ~w(listen_address port client_port excluded reservations)
  @defaults %{
    "dhcpv4" => %{"listen_address" => "0.0.0.0", "port" => 67, "client_port" => 68},
    "dhcpv6" => %{"listen_address" => "::", "port" => 547, "client_port" => 546}
  }

  def normalize(type, config, path) when is_map(config) do
    config = Map.merge(@defaults[type], config)
    size = if type == "dhcpv4", do: 4, else: 8

    with :ok <- fields(config, size, path),
         {:ok, net} <- subnet(config["subnet"], size, path ++ ["subnet"]),
         {:ok, binding} <- binding(config, net, path),
         {:ok, router} <- router(config, net, path),
         {:ok, dns} <- dns_servers(config["dns_servers"], size, path ++ ["dns_servers"]),
         {:ok, pool} <- pool(config, net, path),
         {:ok, excluded} <-
           exclusions(Map.get(config, "excluded", []), pool, path ++ ["excluded"]),
         protected =
           [binding["server_id"], router["router"]] |> Enum.reject(&is_nil/1) |> Enum.uniq(),
         :ok <- protect_pool(pool, protected, excluded, path),
         blocked = MapSet.new(protected ++ excluded),
         {:ok, reserved} <-
           reservations(
             Map.get(config, "reservations", []),
             net,
             blocked,
             path ++ ["reservations"]
           ) do
      {:ok,
       config
       |> Map.merge(binding)
       |> Map.merge(router)
       |> Map.merge(%{
         "subnet" => net.cidr,
         "range_start" => tuple_ntoa(pool.first),
         "range_end" => tuple_ntoa(pool.last),
         "dns_servers" => dns,
         "excluded" => excluded,
         "reservations" => reserved
       })}
    end
  end

  def normalize(_, _, path), do: err(path, :invalid_type, "config must be a map")

  defp fields(config, size, path) do
    {required, optional} =
      if size == 4,
        do: {@required, ["router" | @optional]},
        else: {["preferred_lifetime" | @required], @optional}

    with :ok <- shape(config, required, optional, path),
         {:ok, lease} <- integer(config["lease_time"], 60, 31_536_000, path ++ ["lease_time"]),
         {:ok, _} <-
           integer(
             Map.get(config, "preferred_lifetime", lease),
             1,
             lease,
             path ++ ["preferred_lifetime"]
           ),
         {:ok, port} <- integer(config["port"], 1, 65_535, path ++ ["port"]),
         {:ok, client} <- integer(config["client_port"], 1, 65_535, path ++ ["client_port"]) do
      if port == client,
        do: err(path ++ ["client_port"], :invalid_value, "client and server ports must differ"),
        else: :ok
    end
  end

  defp binding(config, net, path) do
    interface = config["interface"]

    with true <-
           (is_binary(interface) and
              Regex.match?(~r/\A[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}\z/, interface)) or
             err(path ++ ["interface"], :invalid_value, "expected a network interface name"),
         {:ok, listen} <- address(config["listen_address"], net.size, path ++ ["listen_address"]),
         {:ok, server} <- address(config["server_id"], net.size, path ++ ["server_id"]) do
      cond do
        interface in ["lo", "lo0"] ->
          loopback = if net.size == 4, do: "127.0.0.1", else: "::1"

          if tuple_ntoa(listen) == loopback and server == listen and config["port"] >= 1024 and
               config["client_port"] >= 1024 do
            {:ok, %{"listen_address" => loopback, "server_id" => loopback}}
          else
            err(
              path ++ ["listen_address"],
              :invalid_address,
              "loopback testing requires matching loopback addresses and unprivileged ports"
            )
          end

        tuple_to_bits(listen) != 0 ->
          err(
            path ++ ["listen_address"],
            :invalid_address,
            "LAN listener must use the family wildcard address"
          )

        not host?(server, net) ->
          err(
            path ++ ["server_id"],
            :invalid_address,
            "server must be a usable address of this subnet"
          )

        true ->
          {:ok, %{"listen_address" => tuple_ntoa(listen), "server_id" => tuple_ntoa(server)}}
      end
    end
  end

  defp subnet(value, size, path) do
    with true <- is_binary(value) and byte_size(value) <= 49,
         [base, length] <- String.split(value, "/"),
         true <- Regex.match?(~r/\A[1-9][0-9]{0,2}\z/, length),
         {:ok, ip} <- address(base, size, path),
         true <- unicast?(ip),
         prefix = String.to_integer(length),
         true <- prefix < tuple_width(ip),
         count = Bitwise.bsl(1, tuple_width(ip) - prefix),
         first = tuple_to_bits(ip),
         true <- rem(first, count) == 0 do
      # Exclude subnet zero (including IPv6 subnet-router anycast) and IPv4 broadcast.
      last = first + count - if(size == 4, do: 2, else: 1)
      {:ok, %{size: size, cidr: tuple_ntoa(ip) <> "/" <> length, hosts: (first + 1)..last//1}}
    else
      _ -> err(path, :invalid_cidr, "expected an aligned unicast subnet in this address family")
    end
  end

  defp address(value, size, path) do
    with true <-
           is_binary(value) and byte_size(value) <= 45 and
             Regex.match?(~r/\A[0-9a-fA-F:.]+\z/, value),
         {:ok, ip} when tuple_size(ip) == size <-
           :inet.parse_strict_address(String.to_charlist(value)) do
      {:ok, ip}
    else
      _ -> err(path, :invalid_address, "expected an IP address in this address family")
    end
  end

  defp unicast?({169, 254, _, _}), do: false
  defp unicast?({first, _, _, _}), do: first in 1..223 and first != 127

  defp unicast?({first, _, _, _, _, _, _, _}),
    do: first in 0x2000..0x3FFF or first in 0xFC00..0xFDFF

  defp host?(ip, net), do: unicast?(ip) and tuple_to_bits(ip) in net.hosts

  defp host(value, net, path) do
    with {:ok, ip} <- address(value, net.size, path) do
      if host?(ip, net),
        do: {:ok, ip},
        else: err(path, :invalid_address, "expected a usable host in this subnet")
    end
  end

  defp router(%{"router" => router}, net, path) do
    with {:ok, ip} <- host(router, net, path ++ ["router"]),
         do: {:ok, %{"router" => tuple_ntoa(ip)}}
  end

  defp router(_, _, _), do: {:ok, %{}}

  defp dns_servers([], _, path),
    do: err(path, :invalid_value, "at least one DNS server is required")

  defp dns_servers(values, size, path) do
    with {:ok, servers} <- bounded_list(values, 4, path),
         {:ok, ips} <- map_indexed(servers, &address(&1, size, &2), path),
         :ok <- unique_values(ips, path) do
      if Enum.all?(ips, &unicast?/1),
        do: {:ok, Enum.map(ips, &tuple_ntoa/1)},
        else: err(path, :invalid_address, "DNS servers must be unicast addresses")
    end
  end

  defp pool(config, net, path) do
    with {:ok, first} <- host(config["range_start"], net, path ++ ["range_start"]),
         {:ok, last} <- host(config["range_end"], net, path ++ ["range_end"]) do
      if (tuple_to_bits(last) - tuple_to_bits(first)) in 0..(@max_addresses - 1) do
        {:ok, %{first: first, last: last, net: net}}
      else
        err(
          path ++ ["range_end"],
          :invalid_value,
          "pool must contain 1..#{@max_addresses} addresses in ascending order"
        )
      end
    end
  end

  defp exclusions(values, pool, path) do
    with {:ok, list} <- bounded_list(values, @max_addresses, path),
         {:ok, ips} <- map_indexed(list, &host(&1, pool.net, &2), path),
         :ok <- unique_values(ips, path) do
      if Enum.all?(ips, &(&1 >= pool.first and &1 <= pool.last)) do
        {:ok, ips |> Enum.sort() |> Enum.map(&tuple_ntoa/1)}
      else
        err(path, :invalid_address, "exclusions must be inside the dynamic pool")
      end
    end
  end

  defp protect_pool(pool, protected, excluded, path) do
    conflict =
      Enum.any?(protected -- excluded, fn value ->
        {:ok, ip} = :inet.parse_strict_address(String.to_charlist(value))
        ip >= pool.first and ip <= pool.last
      end)

    if conflict,
      do:
        err(
          path ++ ["excluded"],
          :invalid_value,
          "exclude the server and router from the dynamic pool"
        ),
      else: :ok
  end

  defp reservations(values, net, blocked, path) do
    with {:ok, list} <- bounded_list(values, @max_addresses, path),
         {:ok, entries} <- map_indexed(list, &reservation(&1, net, blocked, &2), path),
         :ok <- unique_values(Enum.map(entries, & &1["ip"]), path),
         :ok <- unique_values(Enum.map(entries, &Map.delete(&1, "ip")), path) do
      {:ok, Enum.sort_by(entries, & &1["ip"])}
    end
  end

  defp reservation(entry, net, blocked, path) when is_map(entry) do
    with {:ok, id} <- client(entry, net.size, path),
         {:ok, ip} <- host(entry["ip"], net, path ++ ["ip"]) do
      ip = tuple_ntoa(ip)

      if MapSet.member?(blocked, ip),
        do: err(path ++ ["ip"], :invalid_address, "address is excluded or in use"),
        else: {:ok, Map.put(id, "ip", ip)}
    end
  end

  defp reservation(_, _, _, path), do: err(path, :invalid_type, "expected a reservation table")

  defp client(entry, 4, path) do
    with :ok <- shape(entry, ~w(mac ip), [], path) do
      mac = entry["mac"]

      if is_binary(mac) and mac != "00:00:00:00:00:00" and
           Regex.match?(~r/\A[0-9a-f][02468ace](:[0-9a-f]{2}){5}\z/i, mac),
         do: {:ok, %{"mac" => String.downcase(mac)}},
         else: err(path ++ ["mac"], :invalid_identity, "expected a unicast Ethernet MAC address")
    end
  end

  defp client(entry, 8, path) do
    with :ok <- shape(entry, ~w(duid iaid ip), [], path),
         {:ok, iaid} <- integer(entry["iaid"], 0, 0xFFFFFFFF, path ++ ["iaid"]) do
      duid = entry["duid"]

      if is_binary(duid) and Regex.match?(~r/\A(?:[0-9a-fA-F]{2}){3,130}\z/, duid),
        do: {:ok, %{"duid" => String.downcase(duid), "iaid" => iaid}},
        else: err(path ++ ["duid"], :invalid_identity, "expected a hexadecimal 3..130 byte DUID")
    end
  end

  # Only check new DHCP listeners. Existing DNS and Flow Audit targets retain their semantics.
  def validate_listeners(services) do
    running = Enum.filter(services, &(&1["desired_state"] == "running"))
    {dhcp, others} = Enum.split_with(running, &(&1["type"] in ~w(dhcpv4 dhcpv6)))

    case Enum.find(dhcp, fn server -> Enum.any?(others, &overlap?(server, &1["config"])) end) do
      nil ->
        :ok

      server ->
        err(
          ["services", server["id"], "config", "port"],
          :listener_conflict,
          "DHCP listener overlaps another UDP service"
        )
    end
  end

  defp overlap?(server, %{"transports" => transports, "listen" => listen}) do
    Enum.any?(~w(udp doq), fn protocol ->
      transport = transports[protocol]
      scope = Map.get(transport, "listen", listen)

      transport["enabled"] and transport["port"] == server["config"]["port"] and
        overlaps_scope?(server, scope)
    end)
  end

  defp overlap?(server, other) do
    server["config"]["port"] == other["port"] and
      overlaps_address?(server, other["listen_address"])
  end

  defp overlaps_scope?(server, %{"addresses" => addresses}),
    do: Enum.any?(addresses, &overlaps_address?(server, &1))

  defp overlaps_scope?(%{"type" => "dhcpv4"}, scope), do: scope["mode"] in ~w(all all_ipv4)
  defp overlaps_scope?(%{"type" => "dhcpv6"}, scope), do: scope["mode"] in ~w(all all_ipv6)

  defp overlaps_address?(server, address) do
    listen = server["config"]["listen_address"]
    wildcard = @defaults[server["type"]]["listen_address"]

    String.contains?(address, ":") == String.contains?(listen, ":") and
      (listen == wildcard or address in [listen, wildcard])
  end
end
