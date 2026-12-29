defmodule YellowDog.Management.NodeWorkflowLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias YellowDog.Management.{Domain, DomainFixtures, Repo}
  alias YellowDog.ManagementUI.DnsSettings

  @endpoint YellowDog.ManagementUI.Endpoint

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    worker = mutate("create_worker", %{"id" => "node-a", "name" => "Node A"})
    mutate("create_worker", %{"id" => "node-b", "name" => "Node B"})
    %{conn: build_conn(), worker: worker}
  end

  test "four tabs load directly and reads never publish or fabricate service state", %{conn: conn} do
    for suffix <- ~w(dashboard connection services targets dns) do
      {:ok, view, html} = live(conn, "/server/node-a/#{suffix}")
      assert has_element?(view, "#worker-tabs a", "Basic information")
      assert has_element?(view, "#worker-tabs a", "Authentication & connection")
      assert has_element?(view, "#worker-tabs a", "Services")
      assert has_element?(view, "#worker-tabs a", "Configuration target")
      assert html =~ "Actual runtime state is unknown"
      refute has_element?(view, "#assignment-form")
      assert {:error, %{code: "not_found"}} = Domain.get_target("node-a")
    end
  end

  test "service buttons publish start and stop without applying other saved changes", %{
    conn: conn,
    worker: worker
  } do
    service =
      mutate("put_service", DomainFixtures.service("node-a", worker["revision"], "stopped"))

    first =
      mutate("confirm_target", %{
        "worker_id" => "node-a",
        "expected_revision" => service["worker_revision"]
      })

    assert [%{"config" => published_config}] = first["plan"]["services"]

    draft_config = Map.put(service["config"], "port", 5399)

    mutate("update_service", %{
      "worker_id" => "node-a",
      "service_id" => service["id"],
      "expected_revision" => first["worker_revision"],
      "desired_state" => "running",
      "config" => draft_config
    })

    {:ok, view, _html} = live(conn, "/server/node-a/services")
    toggle = "button#dns-run-toggle"
    assert has_element?(view, toggle <> "[phx-value-state=running]", "Start DNS")
    view |> element(toggle, "Start DNS") |> render_click()
    assert has_element?(view, toggle <> "[phx-value-state=stopped]", "Stop DNS")

    assert {:ok, %{"revision" => 2, "plan" => %{"services" => [running]}}} =
             Domain.get_target("node-a")

    assert running["desired_state"] == "running"
    assert running["config"] == published_config

    view |> element(toggle, "Stop DNS") |> render_click()
    assert has_element?(view, toggle <> "[phx-value-state=running]", "Start DNS")

    assert {:ok, %{"revision" => 3, "plan" => %{"services" => [stopped]}}} =
             Domain.get_target("node-a")

    assert stopped == %{running | "desired_state" => "stopped"}

    assert [%{"desired_state" => "stopped", "config" => ^draft_config}] =
             Domain.list_services("node-a")

    assert {:error, %{code: "not_found"}} = Domain.get_target("node-b")
  end

  test "starting configured DNS creates its first target", %{conn: conn, worker: worker} do
    mutate("put_service", DomainFixtures.service("node-a", worker["revision"], "stopped"))
    {:ok, view, _html} = live(conn, "/server/node-a/services")
    view |> element("#dns-run-toggle", "Start DNS") |> render_click()

    assert {:ok, %{"revision" => 1, "plan" => %{"services" => [%{"desired_state" => "running"}]}}} =
             Domain.get_target("node-a")
  end

  test "create and edit persist offline desired configuration without publishing", %{conn: conn} do
    {:ok, view, _} = live(conn, "/server/node-a/dns")
    request = %{"service" => fields("stopped", "5301"), "_submission" => intent(view)}
    render_submit(view, "save_service", request)
    render_submit(view, "save_service", request)
    [service] = Domain.list_services("node-a")
    assert service["desired_state"] == "stopped"
    assert {:error, %{code: "not_found"}} = Domain.get_target("node-a")
    assert Domain.list_services("node-b") == []

    {:ok, fresh, _} = live(build_conn(), "/server/node-a/dns")
    refute has_element?(fresh, "input[name='service[id]']")
    submit(fresh, "save_service", %{"service" => fields("running", "5302")})

    assert [
             %{
               "config" => %{"transports" => %{"udp" => %{"port" => 5302}}},
               "desired_state" => "running"
             }
           ] =
             Domain.list_services("node-a")

    assert {:error, %{code: "not_found"}} = Domain.get_target("node-a")
    response = get(build_conn(), "/api/workers/node-a")
    assert response.status == 200
    assert response.resp_body =~ "5302"
  end

  test "DNS policy keeps query sources and directs forwarding and recursion to resources", %{
    conn: conn
  } do
    {:ok, settings, _html} = live(conn, "/server/node-a/dns")
    refute has_element?(settings, "input[name='service[recursion]']")
    assert has_element?(settings, "select[name='service[mode]'] option[value=all][selected]")
    assert has_element?(settings, "#dns-udp-settings input[value='53']")
    submit(settings, "save_service", %{"service" => fields("running", "53")})
    {:ok, policy, _html} = live(build_conn(), "/server/node-a/dns/policy")

    refute has_element?(policy, "[name='service[recursion]']")
    refute has_element?(policy, "[name='service[forward_zones]']")
    assert has_element?(policy, "a[href='/management/dns/views']", "Manage DNS Views and Zones")

    submit(policy, "save_service", %{
      "service" => %{"allow_query" => "10.10.10.5/24\n192.168.0.0/16"}
    })

    assert {:ok, preview} = Domain.preview_target("node-a")
    assert [%{"config" => config}] = preview["plan"]["services"]
    assert config["recursion"] == false
    assert config["allow_query"] == ["10.10.10.0/24", "192.168.0.0/16"]
    assert has_element?(policy, "textarea[name='service[allow_query]']", "192.168.0.0/16")
  end

  test "logging edits leave legacy listeners intact and diagnostics on their original clock", %{
    conn: conn,
    worker: worker
  } do
    diagnostics = %{
      "starts_at" => 1_700_000_000,
      "expires_at" => 1_700_000_060,
      "reveal_names" => true
    }

    logging = %{
      "categories" => ~w(response query),
      "sample_ppm" => 42,
      "diagnostics" => diagnostics
    }

    args =
      put_in(DomainFixtures.service("node-a", worker["revision"]), ["config", "logging"], logging)

    mutate("put_service", args)
    {:ok, view, _} = live(conn, "/server/node-a/dns")

    assert has_element?(view, "#dns-log-diagnostics", "2023-11-14T22:14:20Z")
    assert has_element?(view, "#dns-log-diagnostics", "Reveals query names")
    assert has_element?(view, "#dns-log-sample[value='42']")
    assert has_element?(view, "#dns-logging-settings input[value='response'][checked]")
    refute has_element?(view, "#dns-logging-settings input[value='general'][checked]")

    # Submitting unchanged checkboxes in DOM order must preserve the sparse draft.
    assert view |> form("#service-form") |> render_submit() =~ "Configuration saved"
    assert [saved] = Domain.list_services("node-a")
    assert saved["config"] == args["config"]

    fields = %{"categories" => ~w(general response), "sample_ppm" => "0", "slow_ms" => "800"}
    view |> form("#service-form", service: %{logging: fields}) |> render_submit()
    assert [saved] = Domain.list_services("node-a")
    assert Map.delete(saved["config"], "logging") == Map.delete(args["config"], "logging")

    assert saved["config"]["logging"] == %{
             "categories" => ~w(general response),
             "sample_ppm" => 0,
             "slow_ms" => 800,
             "diagnostics" => diagnostics
           }

    {:ok, preview, _} = live(build_conn(), "/server/node-a/targets")
    preview |> element("button[phx-click='preview']") |> render_click()

    assert has_element?(
             preview,
             "#target-preview p",
             "DNS logs general, response · 0 ppm · slow ≥ 800 ms"
           )

    assert has_element?(preview, "#target-preview p", "Reveals query names")

    params = DnsSettings.form_params(saved)
    # An unchecked checkbox group is omitted entirely by the browser.
    fields = %{"sample_ppm" => "0", "slow_ms" => "800", "remove_diagnostics" => "true"}
    submit(view, "save_service", %{"service" => Map.put(params, "logging", fields)})
    assert [saved] = Domain.list_services("node-a")

    assert saved["config"]["logging"] == %{
             "categories" => [],
             "sample_ppm" => 0,
             "slow_ms" => 800
           }

    refute has_element?(view, "#dns-log-diagnostics")
    refute has_element?(view, "#dns-logging-settings input[checked]")
    assert {:error, %{code: "not_found"}} = Domain.get_target("node-a")
  end

  test "listener edits preserve other policies and cannot introduce a diagnostic window" do
    config = %{"listen" => %{"mode" => "all"}, "views" => [], "logging" => %{"slow_ms" => 70}}

    fields =
      DnsSettings.form_params(%{"config" => config})
      |> put_in(["transports", "udp", "port"], "5300")

    for params <- [
          Map.delete(fields, "logging"),
          put_in(fields, ["logging", "diagnostics"], %{"reveal_clients" => true})
        ] do
      assert {:ok, updated} = DnsSettings.config(params, config)
      assert updated["transports"]["udp"]["port"] == 5300
      assert updated["views"] == []
      assert updated["logging"] == config["logging"]
    end

    assert {:ok, defaults} = DnsSettings.config(DnsSettings.form_params(nil), %{})
    refute Map.has_key?(defaults, "logging")

    assert {:error, _} =
             DnsSettings.config(put_in(fields, ["logging", "sample_ppm"], "1.5"), config)
  end

  test "invalid policy CIDR displays a field error and saves nothing", %{
    conn: conn,
    worker: worker
  } do
    mutate("put_service", DomainFixtures.service("node-a", worker["revision"]))
    before = Domain.list_services("node-a")
    {:ok, view, _} = live(conn, "/server/node-a/dns/policy")

    html = submit(view, "save_service", %{"service" => %{"allow_query" => "10.0.0.0/33"}})
    assert html =~ "invalid_cidr"
    assert Domain.list_services("node-a") == before
  end

  test "DNS settings ignore forged identifiers and update only the selected Worker", %{
    conn: conn,
    worker: worker
  } do
    service =
      mutate("put_service", DomainFixtures.service("node-a", worker["revision"], "stopped"))

    {:ok, view, _} = live(conn, "/server/node-a/dns")

    inputs =
      fields("running", "5399") |> Map.merge(%{"id" => "forged-rename", "worker_id" => "node-b"})

    assert submit(view, "save_service", %{"service" => inputs}) =~ "Configuration saved"
    assert [saved] = Domain.list_services("node-a")
    assert saved["id"] == service["id"]
    assert saved["instance_id"] == service["instance_id"]
    assert saved["config"]["transports"]["udp"]["port"] == 5399
    assert Domain.list_services("node-b") == []
  end

  test "polling retains dirty fields and original revision; conflict reload is explicit", %{
    conn: conn,
    worker: worker
  } do
    {:ok, view, _} = live(conn, "/server/node-a/dashboard")

    render_change(view, "validate_worker", %{
      "worker" => %{"name" => "Unsaved", "profile_name" => "custom"}
    })

    mutate("update_worker", %{
      "id" => "node-a",
      "name" => "API write",
      "expected_revision" => worker["revision"]
    })

    send(view.pid, :refresh_connection)
    assert has_element?(view, "#node-workflow[data-dirty='true']")
    assert has_element?(view, "input[name='worker[name]'][value='Unsaved']")

    assert submit(view, "save_worker", %{
             "worker" => %{"name" => "Unsaved", "profile_name" => "custom"}
           }) =~ "revision_conflict"

    assert has_element?(view, "input[name='worker[name]'][value='Unsaved']")
    view |> element("button[phx-click='reload'][data-confirm]") |> render_click()
    assert has_element?(view, "input[name='worker[name]'][value='API write']")
    assert has_element?(view, "#node-workflow[data-dirty='false']")
  end

  test "target publication requires reviewed revision and rejects concurrent changes after polling",
       %{conn: conn, worker: worker} do
    service =
      mutate("put_service", DomainFixtures.service("node-a", worker["revision"], "stopped"))

    {:ok, view, _} = live(conn, "/server/node-a/targets")
    token = intent(view)
    render_click(view, "confirm_target", %{"_submission" => token})
    assert {:error, %{code: "not_found"}} = Domain.get_target("node-a")
    view |> element("button[phx-click='preview']") |> render_click()
    assert has_element?(view, "#target-preview", "Bound saved configuration revision: 2")

    mutate("put_service", %{
      DomainFixtures.service("node-a", service["worker_revision"], "running")
      | "config" => %{"listen_address" => "127.0.0.1", "port" => 5398}
    })

    send(view.pid, :refresh_connection)
    html = view |> element("button[phx-click='confirm_target']") |> render_click()
    assert html =~ "revision_conflict"
    assert {:error, %{code: "not_found"}} = Domain.get_target("node-a")
    view |> element("button[phx-click='preview']") |> render_click()
    publish = %{"_submission" => intent(view)}
    render_click(view, "confirm_target", publish)
    render_click(view, "confirm_target", publish)
    assert [%{"revision" => 1}] = Domain.list_worker_target_history("node-a")
    assert has_element?(view, "#selected-target", "Immutable published target revision 1")
    assert has_element?(view, "#worker-applied-revision", "None")
  end

  test "scoped references link to Data editors and historical exports stay immutable", %{
    conn: conn,
    worker: worker
  } do
    service =
      mutate("put_service", DomainFixtures.service("node-a", worker["revision"], "stopped"))

    zone = mutate("create_zone", DomainFixtures.zone("node-reference.test."))

    version =
      mutate("confirm_zone", %{"id" => zone["id"], "expected_revision" => zone["revision"]})

    mutate("assign", %{
      "worker_id" => "node-a",
      "service_id" => service["id"],
      "resource_version_id" => version["id"],
      "expected_revision" => service["worker_revision"]
    })

    {:ok, view, _} = live(conn, "/server/node-a/dns/policy")
    assert has_element?(view, "#service-references", "node-reference.test.")

    assert has_element?(
             view,
             "#service-references a[href='/management/dns/views']"
           )

    assert has_element?(
             view,
             "#service-references a[href='/server/node-a/dns/acl/#{service["id"]}']"
           )

    refute has_element?(view, "#assignment-form")
    render_patch(view, "/server/node-a/targets")
    view |> element("button[phx-click='preview']") |> render_click()
    view |> element("button[phx-click='confirm_target']") |> render_click()
    export = get(build_conn(), "/api/workers/node-a/targets/1/export")
    assert export.status == 200
    {:ok, current} = Domain.get_worker("node-a")
    mutate("put_service", DomainFixtures.service("node-a", current["revision"], "running"))
    render_patch(view, "/server/node-a/targets")
    view |> element("button[phx-click='preview']") |> render_click()
    view |> element("button[phx-click='confirm_target']") |> render_click()
    {:ok, historical, _} = live(build_conn(), "/server/node-a/targets/1")
    assert has_element?(historical, "#selected-target", "revision 1")
    assert has_element?(historical, "a[href='/api/workers/node-a/targets/1/export']")
    assert get(build_conn(), "/api/workers/node-a/targets/1/export").resp_body == export.resp_body
    refute render(historical) =~ "node-b/targets"
  end

  defp fields(state, port) do
    DnsSettings.form_params(nil)
    |> Map.merge(%{"desired_state" => state, "mode" => "specific", "addresses" => "127.0.0.1"})
    |> put_in(["transports", "udp", "port"], port)
  end

  defp submit(view, event, params),
    do: render_submit(view, event, Map.put(params, "_submission", intent(view)))

  defp intent(view),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#submission-intent")
      |> LazyHTML.attribute("value")
      |> hd()

  defp mutate(operation, params) do
    assert {:ok, result} = Domain.mutate(operation, params, "fixture", Ecto.UUID.generate())
    result
  end
end
