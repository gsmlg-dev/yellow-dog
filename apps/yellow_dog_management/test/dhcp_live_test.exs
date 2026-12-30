defmodule YellowDog.ManagementUI.DhcpLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias YellowDog.Management.{DhcpLeases, Domain, IntegrationSettings, Repo, WorkerConnections}
  alias YellowDog.ManagementUI.{DhcpSettings, FlowAuditSettings, PubSub}

  @endpoint YellowDog.ManagementUI.Endpoint

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    assert {:ok, _} =
             Domain.mutate(
               "create_worker",
               %{"id" => "lan-node", "name" => "LAN"},
               "operator",
               Ecto.UUID.generate()
             )

    :ok
  end

  defp settings("dhcpv4") do
    Map.merge(DhcpSettings.form_params("dhcpv4", nil), %{
      "interface" => "eth0",
      "server_id" => "192.168.1.2",
      "subnet" => "192.168.1.0/24",
      "range_start" => "192.168.1.100",
      "range_end" => "192.168.1.199",
      "router" => "192.168.1.1",
      "dns_servers" => "192.168.1.2\n192.168.1.3",
      "excluded" => "192.168.1.110",
      "reservations" => "02:00:00:00:00:01 192.168.1.50"
    })
  end

  defp settings("dhcpv6") do
    Map.merge(DhcpSettings.form_params("dhcpv6", nil), %{
      "interface" => "eth0",
      "server_id" => "fd00:1::2",
      "subnet" => "fd00:1::/64",
      "range_start" => "fd00:1::100",
      "range_end" => "fd00:1::1ff",
      "dns_servers" => "fd00:1::2",
      "excluded" => "fd00:1::110",
      "reservations" => "00030001020000000001 1 fd00:1::50"
    })
  end

  test "each family has its own draft, preview, publication and published run control" do
    for type <- ~w(dhcpv4 dhcpv6) do
      {:ok, view, _} = live(build_conn(), "/server/lan-node/services")

      view
      |> element("#worker-service-cards a[href='/server/lan-node/#{type}']")
      |> render_click()

      assert_patch(view, "/server/lan-node/#{type}")
      assert has_element?(view, "[data-nav-item='#{type}_data'][aria-current='page']")
      assert has_element?(view, "#service-form option[value='stopped'][selected]")
      refute has_element?(view, "#dhcp-run-toggle")

      assert view |> form("#service-form", service: settings(type)) |> render_submit() =~
               "Configuration saved."

      assert has_element?(view, "#dhcp-status", "Not yet published")
      assert has_element?(view, "#dhcp-lease-status", "Worker offline")
      refute has_element?(view, "#dhcp-leases", "No active leases")
      refute has_element?(view, "#dhcp-run-toggle")

      updated = Map.put(settings(type), "lease_time", "7200")

      assert view |> form("#service-form", service: updated) |> render_submit() =~
               "Configuration saved."

      assert {:ok, worker} = Domain.get_worker("lan-node")
      service = Enum.find(worker["services"], &(&1["type"] == type))
      assert DhcpSettings.form_params(type, service) == updated
      assert service["config"]["lease_time"] == 7200
    end

    assert {:error, %{code: "not_found"}} = Domain.get_target("lan-node")
    {:ok, view, _} = live(build_conn(), "/server/lan-node/targets")
    view |> element("button[phx-click='preview']") |> render_click()
    assert has_element?(view, "#target-preview", "DHCPv4 on eth0")
    assert has_element?(view, "#target-preview", "DHCPv6 on eth0")
    view |> element("button[phx-click='confirm_target']") |> render_click()

    for type <- ~w(dhcpv4 dhcpv6), state <- ~w(running stopped) do
      {:ok, editor, _} = live(build_conn(), "/server/lan-node/#{type}")
      editor |> element("#dhcp-run-toggle") |> render_click()
      assert has_element?(editor, "#dhcp-status", "Published state: #{state}")
      assert has_element?(editor, "#dhcp-lease-status", "Worker offline")
      assert {:ok, target} = Domain.get_target("lan-node")
      assert length(target["plan"]["services"]) == 2

      for service <- target["plan"]["services"] do
        assert service["desired_state"] == if(service["type"] == type, do: state, else: "stopped")
        assert service["config"]["lease_time"] == 7200
      end
    end
  end

  test "invalid pool and reservation edits leave saved settings untouched" do
    for type <- ~w(dhcpv4 dhcpv6) do
      {:ok, view, _} = live(build_conn(), "/server/lan-node/#{type}")
      params = settings(type)

      assert view
             |> form("#service-form", service: %{params | "reservations" => "\nmalformed"})
             |> render_submit() =~ "Reservation line 2"

      for {key, value} <- [
            {"excluded", params["server_id"]},
            {"range_end", params["server_id"]},
            {"lease_time", "59"},
            {"reservations", params["reservations"] <> "\n" <> params["reservations"]}
          ] do
        view |> form("#service-form", service: Map.put(params, key, value)) |> render_submit()
        assert has_element?(view, "#node-command-error", "Configuration validation failed")
        assert has_element?(view, "#node-command-error", key)
      end
    end

    assert {:ok, %{"services" => []}} = Domain.get_worker("lan-node")

    assert {:error, _} =
             DhcpSettings.settings("dhcpv6", %{
               settings("dhcpv6")
               | "preferred_lifetime" => "3601"
             })

    assert {:error, _} =
             DhcpSettings.settings("dhcpv4", %{settings("dhcpv4") | "router" => "::1"})
  end

  test "search and page applied leases, clear the page as soon as the Worker goes offline" do
    connect_worker()
    :ok = Phoenix.PubSub.subscribe(PubSub, DhcpLeases.topic("lan-node"))

    path = "/server/lan-node/dhcpv4"
    assert get(build_conn(), path).status == 200
    refute_received {:dhcp_lease_query, _, _}
    {:ok, view, _} = live(build_conn(), path)
    reply(1, "", 0, [])
    assert render_async(view) =~ "No active leases."
    assert has_element?(view, "#dhcp-status", "running (last report)")

    view |> form("#dhcp-lease-search", q: "02:00") |> render_submit()
    reply(1, "02:00", 51, Enum.map(1..50, &lease/1))
    assert render_async(view) =~ "192.168.1.101"
    assert has_element?(view, "#dhcp-leases button[phx-click='previous'][disabled]")

    view |> element("#dhcp-leases button[phx-click='next']") |> render_click()
    reply(2, "02:00", 51, [lease(51)])
    assert render_async(view) =~ "192.168.1.151"
    refute has_element?(view, "#dhcp-leases td", "192.168.1.101")
    assert has_element?(view, "#dhcp-leases button[phx-click='next'][disabled]")

    {:ok, _} = WorkerConnections.rotate("lan-node")
    send(view.pid, :refresh_connection)
    assert has_element?(view, "#dhcp-lease-status", "Worker offline")
    refute has_element?(view, "#dhcp-leases table")
    refute has_element?(view, "#dhcp-lease-search")
    refute Jason.encode!(Domain.list_audit()) =~ "192.168.1.151"
  end

  test "show pool pressure and storage errors only while the current service is healthy" do
    {token, report} = connect_worker()
    :ok = Phoenix.PubSub.subscribe(PubSub, DhcpLeases.topic("lan-node"))
    {:ok, view, _} = live(build_conn(), "/server/lan-node/dhcpv4")
    reply(1, "", 0, [])
    assert render_async(view) =~ "No active leases."
    refute has_element?(view, "#dhcp-health")

    health = %{
      "leases" => 90,
      "offers" => 0,
      "declined" => 0,
      "capacity" => 99,
      "available" => 9,
      "dropped_packets" => 5,
      "packets" => 342,
      "persistence_errors" => 1,
      "max_latency_us" => 900
    }

    update = fn observation ->
      next = put_in(report, ["services", "office-dhcp"], observation)
      assert {:ok, _} = WorkerConnections.connect(token, next)
      send(view.pid, :refresh_connection)
    end

    update.(%{"state" => "running", "dhcp" => health})
    assert has_element?(view, "#dhcp-health", "Low pool capacity")
    assert has_element?(view, "#dhcp-health", "Dropped 5")
    assert has_element?(view, "#dhcp-health", "Lease writes have failed")
    assert has_element?(view, "#dhcp-health", "900 µs")

    update.(%{"state" => "running", "dhcp" => %{health | "available" => 0, "leases" => 99}})
    assert has_element?(view, "#dhcp-health", "Dynamic pool exhausted")
    refute has_element?(view, "#dhcp-health", "Low pool capacity")
    update.(%{"state" => "error", "dhcp_error" => "dhcp_interface_unavailable"})
    assert has_element?(view, "#dhcp-lease-status", "Replies paused")
    refute has_element?(view, "#dhcp-health")
    refute has_element?(view, "#dhcp-lease-search")
    refute_received {:dhcp_lease_query, _, _}
  end

  defp connect_worker do
    {:ok, result} = WorkerConnections.rotate("lan-node")
    {:ok, config, _} = DhcpSettings.settings("dhcpv4", settings("dhcpv4"))

    {:ok, service} =
      Domain.mutate(
        "create_service",
        %{
          "worker_id" => "lan-node",
          "expected_revision" => result["worker"]["revision"],
          "instance_id" => "office-dhcp",
          "type" => "dhcpv4",
          "desired_state" => "running",
          "config" => config
        },
        "operator",
        Ecto.UUID.generate()
      )

    {:ok, target} =
      Domain.mutate(
        "confirm_target",
        %{
          "worker_id" => "lan-node",
          "expected_revision" => service["worker_revision"]
        },
        "operator",
        Ecto.UUID.generate()
      )

    report = %{
      "worker_id" => "lan-node",
      "capabilities" => YellowDog.ConfigSpec.capabilities(target["plan"]),
      "services" => %{
        "office-dhcp" => %{
          "state" => "running",
          "dhcp" => %{"leases" => 0, "offers" => 0, "declined" => 0}
        }
      },
      "applied_revision" => target["revision"],
      "applied_digest" => target["digest"],
      "apply_error" => nil
    }

    assert {:ok, _} = WorkerConnections.connect(result["token"], report)
    {result["token"], report}
  end

  defp reply(page, q, total, rows) do
    assert_receive {:dhcp_lease_query, reply_alias,
                    %{"scope" => scope, "options" => %{"limit" => 50, "page" => ^page, "q" => ^q}}},
                   2_000

    assert scope["service_id"] == "office-dhcp"
    data = Map.merge(scope, %{"leases" => rows, "total" => total, "limit" => 50, "page" => page})
    send(reply_alias, {reply_alias, {:ok, data}})
  end

  defp lease(index) do
    suffix = index |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")

    %{
      "ip" => "192.168.1.#{100 + index}",
      "client" => "02:00:00:00:00:#{suffix}",
      "expires_at" => System.system_time(:second) + 3_600,
      "reserved" => false
    }
  end

  test "another operator publishing a new revision hides old leases and preserves unsaved edits" do
    connect_worker()
    :ok = Phoenix.PubSub.subscribe(PubSub, DhcpLeases.topic("lan-node"))
    {:ok, view, _} = live(build_conn(), "/server/lan-node/dhcpv4")
    reply(1, "", 1, [lease(1)])
    assert render_async(view) =~ "192.168.1.101"

    view |> form("#service-form", service: %{"lease_time" => "5400"}) |> render_change()
    assert has_element?(view, "#dhcp-run-toggle[disabled]")
    {:ok, worker} = Domain.get_worker("lan-node")

    assert {:ok, _} =
             Domain.mutate(
               "confirm_target",
               %{
                 "worker_id" => "lan-node",
                 "expected_revision" => worker["revision"]
               },
               "operator",
               Ecto.UUID.generate()
             )

    send(view.pid, :refresh_connection)
    assert has_element?(view, "#dhcp-lease-status", "Waiting for a current Worker service report")
    refute has_element?(view, "#dhcp-leases table")
    assert has_element?(view, "#service-form input[name='service[lease_time]'][value='5400']")
    refute_received {:dhcp_lease_query, _, _}
  end

  test "configuration readers cannot request leases or edit settings" do
    connect_worker()
    :ok = Phoenix.PubSub.subscribe(PubSub, DhcpLeases.topic("lan-node"))

    original = Application.get_env(:yellow_dog_management, :integration, %{})
    on_exit(fn -> Application.put_env(:yellow_dog_management, :integration, original) end)

    Application.put_env(:yellow_dog_management, :integration, %{
      IntegrationSettings.get()
      | allowed_scopes: ["config:read"]
    })

    {:ok, readonly, _} = live(build_conn(), "/server/lan-node/dhcpv4")
    assert has_element?(readonly, "#service-form fieldset[disabled]")
    refute has_element?(readonly, "#service-form button")
    refute has_element?(readonly, "#dhcp-leases")
    refute has_element?(readonly, "#dhcp-run-toggle")
    refute_received {:dhcp_lease_query, _, _}
  end

  test "Flow Audit can select native identities independently of DHCP configuration" do
    {:ok, view, _} = live(build_conn(), "/server/lan-node/flow-audit")
    assert has_element?(view, "#flow-audit-form option[value=native]")

    form =
      Map.merge(FlowAuditSettings.form_params(nil), %{
        "listen_address" => "192.168.1.2",
        "exporter" => "192.168.1.1",
        "networks" => "192.168.1.0/24",
        "lease_source" => "native"
      })

    assert view |> form("#flow-audit-form", service: form) |> render_change() =~
             "pseudonymous device labels"

    assert view |> form("#flow-audit-form", service: form) |> render_submit() =~
             "Configuration saved."

    assert {:ok, %{"services" => [%{"config" => %{"lease_source" => "native"}}]}} =
             Domain.get_worker("lan-node")
  end
end
