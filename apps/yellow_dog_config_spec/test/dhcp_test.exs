defmodule YellowDog.ConfigSpec.DhcpTest do
  use ExUnit.Case, async: true
  alias YellowDog.ConfigSpec

  @sample File.read!(Path.join(__DIR__, "fixtures/standalone_dhcp.toml"))

  setup do
    {:ok, plan} = ConfigSpec.decode(@sample)
    [v4, v6] = plan["services"]
    %{plan: plan, v4: v4, v6: v6}
  end

  test "standalone dual stack defaults survive TOML and semantic digests", %{
    plan: plan,
    v4: v4,
    v6: v6
  } do
    assert %{"listen_address" => "0.0.0.0", "port" => 67, "client_port" => 68} = v4["config"]

    assert %{"listen_address" => "::", "port" => 547, "client_port" => 546, "excluded" => []} =
             v6["config"]

    assert {:ok, encoded} = ConfigSpec.encode(plan)
    assert {:ok, ^plan} = ConfigSpec.decode(encoded)

    assert {:ok, original} = ConfigSpec.plan_digest(plan)

    equivalent =
      @sample
      |> String.replace("fd00:1::2", "FD00:0001:0:0:0:0:0:2")
      |> String.replace("revision = 1", "revision = 2")

    assert {:ok, reloaded} = ConfigSpec.decode(equivalent)
    assert {:ok, ^original} = ConfigSpec.plan_digest(reloaded)
    assert {:ok, %{"services" => %{"replaced" => []}}} = ConfigSpec.diff(plan, reloaded)
    changed = put_in(plan, ["services", Access.at(1), "config", "preferred_lifetime"], 900)
    assert {:ok, %{"services" => %{"replaced" => ["lan6"]}}} = ConfigSpec.diff(plan, changed)
    refute ConfigSpec.plan_digest(changed) == {:ok, original}
  end

  test "managed plans share the local DHCP contract and keep one service per family", %{
    plan: plan
  } do
    for service <- plan["services"], state <- ~w(running stopped) do
      service = %{service | "desired_state" => state}
      local = %{plan | "services" => [service]}
      assert {:ok, ^local} = ConfigSpec.normalize_plan(local)

      assert {:ok, ^local} = ConfigSpec.normalize_managed_plan(local)
      assert ConfigSpec.capabilities(local) == ["dns", service["type"]]

      assert {:error, [%{code: :duplicate_service_type}]} =
               ConfigSpec.normalize_plan(%{
                 plan
                 | "services" => [service, %{service | "id" => "second"}]
               })

      assert {:error, [%{path: ["services", 0, "resources"]}]} =
               ConfigSpec.normalize_plan(%{
                 plan
                 | "services" => [%{service | "resources" => ["zone"]}]
               })
    end
  end

  test "reported capabilities include stopped services in wire order and preserve DNS-only workers",
       %{plan: plan, v4: v4, v6: v6} do
    assert ConfigSpec.capabilities(nil) == ["dns"]
    assert ConfigSpec.capabilities(%{"services" => []}) == ["dns"]

    audit = %{
      "id" => "monitor",
      "type" => "flow_audit",
      "desired_state" => "running",
      "resources" => [],
      "config" => %{
        "listen_address" => "127.0.0.1",
        "port" => 2055,
        "exporter" => "127.0.0.1",
        "networks" => ["192.168.1.0/24"],
        "lease_source" => "native"
      }
    }

    assert {:ok, staged} = ConfigSpec.normalize_managed_plan(%{plan | "services" => [audit]})
    assert ConfigSpec.capabilities(staged) == ["dns", "flow_audit"]

    assert {:ok, combined} =
             ConfigSpec.normalize_managed_plan(%{
               plan
               | "services" => [v6, audit, %{v4 | "desired_state" => "stopped"}]
             })

    assert ConfigSpec.capabilities(combined) == ~w(dns flow_audit dhcpv4 dhcpv6)
    assert {:ok, encoded} = ConfigSpec.encode(combined)
    assert {:ok, ^combined} = ConfigSpec.decode(encoded)
  end

  test "only explicit loopback addresses on unprivileged ports bypass the LAN server check", %{
    plan: plan
  } do
    for {index, address} <- [{0, "127.0.0.1"}, {1, "::1"}] do
      loop = %{
        "interface" => "lo",
        "server_id" => address,
        "listen_address" => address,
        "port" => 1067,
        "client_port" => 1068
      }

      assert {:ok, _} = normalize(plan, index, loop)

      for invalid <- [
            %{"interface" => "eth0"},
            %{"port" => 67},
            %{"client_port" => 546},
            %{"client_port" => 1067}
          ] do
        assert {:error, _} = normalize(plan, index, Map.merge(loop, invalid))
      end
    end
  end

  test "required fields and cardinality limits are enforced before interpreting lists", %{
    plan: plan
  } do
    for {field, limit} <- [{"dns_servers", 4}, {"excluded", 4_096}, {"reservations", 4_096}] do
      assert {:error, [%{code: :too_many, path: ["services", 0, "config", ^field]}]} =
               normalize(plan, 0, %{field => List.duplicate(nil, limit + 1)})
    end

    for field <-
          ~w(interface server_id subnet range_start range_end dns_servers lease_time preferred_lifetime) do
      missing = update_in(plan, ["services", Access.at(1), "config"], &Map.delete(&1, field))

      assert {:error, [%{code: :missing_field, path: ["services", 1, "config", ^field]}]} =
               ConfigSpec.normalize_plan(missing)
    end
  end

  test "rejects invalid or unsafe LAN settings", %{plan: plan} do
    for {index, fields} <- [
          {0, %{"server_id" => "10.0.0.2"}},
          {0, %{"listen_address" => "192.168.1.2"}},
          {0, %{"interface" => ""}},
          {0, %{"interface" => "eth0/other"}},
          {1, %{"interface" => nil}},
          {0, %{"subnet" => "192.168.1.1/24"}},
          {0, %{"subnet" => "192.168.1.0/33"}},
          {1, %{"subnet" => "fd00:1::/0"}},
          {1, %{"subnet" => "fe80::/64"}},
          {0, %{"range_start" => "192.168.1.0"}},
          {0, %{"range_end" => "192.168.1.255"}},
          {1, %{"range_start" => "fd00:1::"}},
          {1, %{"range_end" => "fd00:2::1"}},
          {0, %{"range_end" => "192.168.1.99"}},
          {0, %{"range_end" => "fd00:1::90"}},
          {1, %{"range_end" => "fd00:1::1100"}},
          {0, %{"router" => "192.168.1.101"}},
          {0, %{"server_id" => "192.168.1.102"}},
          {0, %{"router" => "192.168.2.1"}},
          {1, %{"router" => "fd00:1::1"}},
          {0, %{"preferred_lifetime" => 900}},
          {1, %{"preferred_lifetime" => 3601}},
          {0, %{"lease_time" => 0}},
          {0, %{"dns_servers" => []}},
          {0, %{"dns_servers" => ["224.0.0.1"]}},
          {1, %{"dns_servers" => ["::ffff:10.1.1.1"]}},
          {1, %{"dns_servers" => ["ff02::1"]}},
          {1, %{"dns_servers" => ["fd00:1::2", "FD00:1::2"]}},
          {1, %{"dns_servers" => [123]}},
          {1, %{"port" => 65_536}},
          {0, %{"client_port" => -1}},
          {0, %{"other_key" => true}}
        ] do
      assert {:error, [%{path: ["services", ^index, "config" | _]}]} =
               normalize(plan, index, fields)
    end

    assert {:ok, _} = normalize(plan, 0, %{"router" => "192.168.1.110"})
    assert {:ok, _} = normalize(plan, 1, %{"range_end" => "fd00:1::10ff"})
  end

  test "reservations and exclusions are canonical, unique and disjoint", %{
    plan: plan,
    v4: v4,
    v6: v6
  } do
    [mac] = v4["config"]["reservations"]
    [duid] = v6["config"]["reservations"]
    second = %{"ip" => "fd00:1::101", "duid" => duid["duid"], "iaid" => 2}
    assert {:ok, first} = normalize(plan, 1, %{"reservations" => [duid, second]})
    assert {:ok, ^first} = normalize(plan, 1, %{"reservations" => [second, duid]})
    assert {:ok, _} = normalize(plan, 0, %{"reservations" => [%{mac | "ip" => "192.168.1.150"}]})

    for {index, entries} <- [
          {0, [mac, %{mac | "ip" => "192.168.1.151"}]},
          {0, [mac, %{mac | "mac" => "02:00:00:00:00:02"}]},
          {0, [%{mac | "mac" => "ff:ff:ff:ff:ff:ff"}]},
          {0, [%{mac | "mac" => "00:00:00:00:00:00"}]},
          {0, [%{mac | "mac" => "not-a-mac"}]},
          {0, [%{mac | "ip" => "192.168.1.110"}]},
          {0, [%{mac | "ip" => "192.168.1.2"}]},
          {0, [%{mac | "ip" => "192.168.1.1"}]},
          {1, [duid, %{second | "iaid" => 1}]},
          {1, [duid, %{second | "ip" => "FD00:1::0050"}]},
          {1, [%{duid | "duid" => "0003"}]},
          {1, [%{duid | "duid" => "0003gg"}]},
          {1, [%{duid | "duid" => String.duplicate("ff", 131)}]},
          {1, [%{duid | "iaid" => 0x100000000}]},
          {1, [mac]},
          {0, [duid]},
          {0, [1]}
        ] do
      assert {:error, _} = normalize(plan, index, %{"reservations" => entries})
    end

    for excluded <- [["fd00:1::105", "FD00:1::0105"], ["fd00:1::14"], ["fd00:2::100"]] do
      assert {:error, _} = normalize(plan, 1, %{"excluded" => excluded})
    end
  end

  test "active UDP listener clashes are rejected without blocking stopped or other-family services",
       %{plan: plan, v4: v4, v6: v6} do
    dns = %{
      "id" => "dns",
      "type" => "dns",
      "config" => %{"listen_address" => "192.168.1.2", "port" => 67},
      "desired_state" => "running",
      "resources" => []
    }

    assert {:error, [%{code: :listener_conflict}]} =
             ConfigSpec.normalize_plan(%{plan | "services" => [dns, v4]})

    assert {:ok, _} =
             ConfigSpec.normalize_plan(%{
               plan
               | "services" => [%{dns | "desired_state" => "stopped"}, v4]
             })

    dual = %{"listen" => %{"mode" => "all_ipv6"}, "transports" => %{"udp" => %{"port" => 547}}}

    assert {:error, [%{code: :listener_conflict}]} =
             ConfigSpec.normalize_plan(%{plan | "services" => [%{dns | "config" => dual}, v6]})

    assert {:ok, _} = ConfigSpec.normalize_managed_plan(%{plan | "services" => [dns]})

    flow = %{
      dns
      | "id" => "flows",
        "type" => "flow_audit",
        "config" => %{
          "listen_address" => "0.0.0.0",
          "port" => 67,
          "exporter" => "192.168.1.1",
          "networks" => ["192.168.1.0/24"]
        }
    }

    assert {:error, [%{code: :listener_conflict}]} =
             ConfigSpec.normalize_plan(%{plan | "services" => [v4, flow]})

    assert {:ok, _} =
             ConfigSpec.normalize_plan(%{
               plan
               | "services" => [put_in(flow, ["config", "port"], 547), v6]
             })
  end

  defp normalize(plan, index, changes) do
    plan
    |> update_in(["services", Access.at(index), "config"], &Map.merge(&1, changes))
    |> ConfigSpec.normalize_plan()
  end
end
