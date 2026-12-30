defmodule YellowDog.Management.NavigationLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias YellowDog.Management.{Audit, Domain, DomainFixtures, Idempotency, Repo}
  alias YellowDog.ManagementUI.Layouts

  @endpoint YellowDog.ManagementUI.Endpoint
  @sections ~w(nodes data monitoring system)

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    %{conn: build_conn()}
  end

  test "desktop and mobile navigation contain exactly four ordered groups with zero Workers", %{
    conn: conn
  } do
    assert Domain.list_workers() == []

    for {path, section, item_icons} <- [
          {"/management/servers", "nodes", [workers: "ui:server-network"]},
          {"/management/zones", "data", [mac_database: "ui:ethernet"]},
          {"/management", "monitoring",
           [service_status: "ui:monitor-eye", delivery_status: "ui:cloud-sync"]},
          {"/system/process-map", "system",
           [cloud_providers: "ui:cloud-sync", process_map: "ui:process-tree"]}
        ] do
      {:ok, view, html} = live(conn, path)
      document = LazyHTML.from_fragment(html)

      refute has_element?(view, "svg[data-icon-missing], svg[data-icon-provider]")

      for label <- ["Main navigation", "Mobile navigation"] do
        links = LazyHTML.query(document, "nav[aria-label='#{label}'] a[data-section]")
        assert LazyHTML.attribute(links, "data-section") == @sections

        assert LazyHTML.attribute(LazyHTML.query(links, "svg"), "data-icon") ==
                 ~w(ui:server-network ui:database ui:activity ui:settings)

        assert has_element?(
                 view,
                 "nav[aria-label='#{label}'] a[data-section='#{section}'][aria-current='page']"
               )
      end

      assert has_element?(
               view,
               "#app-sidebar[data-scroll-key='sidebar:#{section}'][data-section='#{section}']"
             )

      assert has_element?(
               view,
               "#mobile-navigation-toggle[aria-controls='app-sidebar'][aria-expanded='false']"
             )

      assert has_element?(
               view,
               "#app-sidebar-navigation[phx-hook='DuskmoonLeftMenu'][data-storage-key]"
             )

      assert has_element?(
               view,
               "#app-sidebar-navigation [data-left-menu-toggle][aria-expanded='true'][aria-controls='app-sidebar-navigation-scroll']"
             )

      assert has_element?(view, "#app-sidebar-navigation details[id][data-nav-group] > summary")

      for {item, icon} <- item_icons do
        assert has_element?(
                 view,
                 "#app-sidebar-navigation [data-nav-item='#{item}'] svg[data-icon='#{icon}']"
               )
      end

      refute has_element?(view, "#app-sidebar-navigation .management-help")

      refute has_element?(view, "#app-sidebar-navigation a[href='#']")

      refute has_element?(
               view,
               "#server-selection-form-select option[selected][value]:not([value=''])"
             )
    end
  end

  test "planned and scope-dependent items have explanations and no navigation or events", %{
    conn: conn
  } do
    for path <- ["/management/servers", "/management/zones", "/management", "/system/process-map"] do
      {:ok, _view, html} = live(conn, path)

      disabled =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#app-sidebar-navigation [aria-disabled='true'][data-nav-item]")

      assert LazyHTML.attribute(disabled, "title") |> Enum.all?(&(&1 != ""))
      assert LazyHTML.attribute(disabled, "aria-label") |> Enum.all?(&(&1 != ""))

      for attribute <- [
            "href",
            "phx-click",
            "phx-change",
            "phx-submit",
            "phx-target",
            "data-phx-link"
          ] do
        assert LazyHTML.attribute(disabled, attribute) == []
      end
    end

    {:ok, view, _} = live(conn, "/management/zones")

    assert has_element?(
             view,
             "[data-nav-item='dns_acls'][href='/management/dns/acl']",
             "ACLs / matching rules"
           )

    for item <- ["dhcpv4_data", "dhcpv6_data"] do
      assert has_element?(view, "[data-nav-item='#{item}'][aria-disabled='true']")
      refute has_element?(view, "[data-nav-item='#{item}']", "Planned")
    end

    assert has_element?(view, "[data-nav-item='ip_database'][href='/system/ip-database']")
  end

  test "scoped DNS pages retain Worker and DNS service and highlight only their owner", %{
    conn: conn
  } do
    worker = mutate("create_worker", %{"id" => "nav-worker", "name" => "Navigation Worker"})

    service =
      mutate("put_service", DomainFixtures.service(worker["id"], worker["revision"], "stopped"))

    zone = mutate("create_zone", DomainFixtures.zone())
    base = "/server/nav-worker/dns"

    for {path, item} <- [
          {"#{base}/zones/import", "dns_views"},
          {"#{base}/zones/#{zone["id"]}/records/bulk", "dns_views"},
          {"#{base}/zones/#{zone["id"]}/records/0/edit", "dns_views"},
          {"#{base}/views/#{service["id"]}", "dns_views"},
          {"#{base}/acl/#{service["id"]}", "dns_acls"}
        ] do
      {:ok, view, html} = live(conn, path <> "?server_id=other&service_id=other#editor")

      assert has_element?(
               view,
               "nav[aria-label='Main navigation'] a[data-section='data'][aria-current='page']"
             )

      assert has_element?(
               view,
               "#server-selection-form-select option[value='nav-worker'][selected]"
             )

      active =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#app-sidebar-navigation a[aria-current='page']")

      assert LazyHTML.attribute(active, "data-nav-item") == [item]
      refute has_element?(view, "[data-nav-item='dns_zones']")

      assert has_element?(view, "[data-nav-item='dns_views'][href='/management/dns/views']")

      acl_path =
        if path =~ service["id"],
          do: "#{base}/acl/#{service["id"]}",
          else: "#{base}/acl"

      assert has_element?(view, "[data-nav-item='dns_acls'][href='#{acl_path}']")
    end
  end

  test "scoped selection accepts only supplied records and does not select the first Worker", %{
    conn: conn
  } do
    mutate("create_worker", %{"id" => "nav-first", "name" => "First Worker"})
    mutate("create_worker", %{"id" => "nav-second", "name" => "Second Worker"})
    {:ok, view, _} = live(conn, "/server/nav-second/dashboard")

    assert has_element?(
             view,
             "#server-selection-form-select option[value='nav-second'][selected]"
           )

    assert has_element?(view, "[data-nav-item='worker_services'][aria-current='page']")

    before = Domain.list_audit()

    view
    |> element("#server-selection-form")
    |> render_change(%{"selection" => %{"id" => "not-registered"}})

    refute_redirected(view)
    assert Domain.list_audit() == before

    assert has_element?(
             view,
             "#server-selection-form-select option[value='nav-second'][selected]"
           )
  end

  test "global Data pages keep their dataset selectors without adding a global Worker selector",
       %{conn: conn} do
    mutate("create_worker", %{"id" => "nav-unselected", "name" => "Unselected Worker"})

    for path <- ["/management/dns/views/fallback/zones", "/management/dns/views"] do
      {:ok, view, _} = live(conn, path)
      refute has_element?(view, "#server-selection-form")
      assert has_element?(view, "[data-nav-item='dns_views'][href='/management/dns/views']")
      refute has_element?(view, "[data-nav-item='dns_zones']")
    end
  end

  test "rendering the navigation shell does not write business, audit, or idempotency state" do
    before = snapshot()

    for path <- ["/management/servers", "/management/zones", "/management", "/system/process-map"] do
      render_component(&Layouts.app/1, current_path: path, flash: %{}, inner_content: "")
    end

    assert snapshot() == before
  end

  defp snapshot do
    {Domain.list_workers(), Domain.list_zones(), Repo.all(Audit), Repo.all(Idempotency)}
  end

  defp mutate(command, payload) do
    assert {:ok, result} =
             Domain.mutate(command, payload, "navigation-test", Ecto.UUID.generate())

    result
  end
end
