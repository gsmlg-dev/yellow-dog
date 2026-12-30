defmodule YellowDog.Management.FlowAuditTest do
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]

  import Phoenix.LiveViewTest,
    only: [
      live: 2,
      form: 3,
      render_change: 1,
      render_patch: 2,
      render_click: 3,
      render_submit: 3,
      render_submit: 1,
      render: 1,
      has_element?: 2,
      has_element?: 3,
      element: 2,
      render_click: 1
    ]

  alias YellowDog.Management.{
    ApplicationAPI,
    Auth,
    ConfigCompiler,
    Domain,
    DomainFixtures,
    FlowAlerts,
    FlowAudit,
    FlowPolicies,
    IntegrationSettings,
    Repo,
    WorkerConnections
  }

  alias YellowDog.ManagementUI.{FlowAuditSettings, WorkerChannel, WorkerSocket}

  @endpoint YellowDog.ManagementUI.Endpoint

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    {:ok, result} = WorkerConnections.create("Office")
    worker = result["worker"]
    dns = mutate("put_service", DomainFixtures.service(worker["id"], worker["revision"]))
    {:ok, caller} = Auth.authenticate(Plug.Test.conn(:get, "/"), :http)
    %{id: worker["id"], dns: dns, token: result["token"], caller: caller}
  end

  test "draft, preview, publication and TOML preserve the independent services", context do
    %{caller: caller, id: id} = context
    attrs = service(context)
    assert {:ok, flow} = ApplicationAPI.command(caller, "service_create", attrs, key())

    assert {:ok, received} =
             ApplicationAPI.query(caller, "service_get", %{
               "worker_id" => id,
               "service_id" => flow["id"]
             })

    assert received["config"] == attrs["config"]
    assert {:error, %{code: "not_found"}} = Domain.get_target(id)

    assert {:error, %{code: "conflict"}} =
             Domain.mutate(
               "create_service",
               %{
                 attrs
                 | "instance_id" => "other",
                   "expected_revision" => flow["worker_revision"]
               },
               "fixture",
               key()
             )

    assert {:ok, preview} =
             ApplicationAPI.query(caller, "worker_target_preview", %{"worker_id" => id})

    assert {:ok, target} =
             ApplicationAPI.command(
               caller,
               "worker_target_publish",
               %{"worker_id" => id, "expected_revision" => preview["worker_revision"]},
               key()
             )

    assert {:ok, exported} = ConfigCompiler.export_target(id)
    assert exported["plan"] == target["plan"]
    assert exported["plan"] == preview["plan"]
    assert [dns, audit] = exported["plan"]["services"]
    assert dns["type"] == "dns"
    assert audit["type"] == "flow_audit"
    assert audit["resources"] == []
    assert audit["config"] == attrs["config"]
    refute Map.has_key?(audit["config"], "views")
    assert {:ok, _, "running"} = FlowAuditSettings.settings(FlowAuditSettings.form_params(flow))
  end

  test "native lease coverage requires a running DHCP observation for the same target", context do
    %{id: id, token: token, dns: dns} = context
    fixture = "../yellow_dog_config_spec/test/fixtures/standalone_dhcp.toml"
    {:ok, plan} = YellowDog.ConfigSpec.decode(File.read!(fixture))
    [lan | _] = plan["services"]

    service =
      mutate("create_service", %{
        "worker_id" => id,
        "instance_id" => lan["id"],
        "type" => lan["type"],
        "desired_state" => "running",
        "config" => lan["config"],
        "expected_revision" => dns["worker_revision"]
      })

    flow =
      DomainFixtures.flow_audit(id, service["worker_revision"])
      |> put_in(["config", "lease_source"], "native")

    {socket, report, target} = connect_worker(context, flow)

    report =
      report
      |> Map.put("capabilities", ~w(dns flow_audit dhcpv4))
      |> put_in(["services", "lan4"], %{"state" => "error"})

    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}
    sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
    assert_invalid(socket, sample)

    observed = %{"state" => "running", "dhcp" => %{"leases" => 1, "offers" => 0, "declined" => 0}}
    ref = push(socket, "report", put_in(report, ["services", "lan4"], observed))
    assert_reply ref, :ok, %{}
    assert_invalid(socket, DomainFixtures.flow_sample(target, "flow_audit"))
    ref = push(socket, "flow_audit", sample)
    assert_reply ref, :ok, %{}
    assert {:ok, worker} = WorkerConnections.authenticated_connection(id, token)

    assert %{lease_status: "ready"} =
             FlowAudit.snapshot(context.caller, Map.put(worker, "id", id))
  end

  test "a first DNS start does not publish an unrelated running audit draft", context do
    flow = mutate("create_service", service(context))

    target =
      mutate("set_service_run_state", %{
        "worker_id" => context.id,
        "service_id" => context.dns["id"],
        "expected_revision" => flow["worker_revision"],
        "desired_state" => "running"
      })

    assert [%{"type" => "dns"}] = target["plan"]["services"]
  end

  test "Worker settings default to stopped and reject duplicate device entries", context do
    form = FlowAuditSettings.form_params(nil)
    assert form["desired_state"] == "stopped"
    assert form["port"] == "2055"
    assert form["history_days"] == "0"
    assert form["response_mode"] == "disabled"
    params = FlowAuditSettings.form_params(service(context))
    assert {:ok, config, "running"} = FlowAuditSettings.settings(params)
    assert config == service(context)["config"]

    assert {:error, _} =
             FlowAuditSettings.settings(%{params | "devices" => "10.1.0.2 a\n10.1.0.2 b"})

    view = get(build_conn(), "/server/#{context.id}/flow-audit")
    assert view.status == 200
    assert view.resp_body =~ "flow-audit-form"
    refute view.resp_body =~ "dns-services"
  end

  test "the editor publishes the OPNsense source and retention period without credentials",
       context do
    params = FlowAuditSettings.form_params(service(context))

    settings = %{
      params
      | "lease_source" => "opnsense",
        "history_days" => "30",
        "response_mode" => "both"
    }

    {:ok, view, _} = live(build_conn(), "/server/#{context.id}/flow-audit")
    changed = view |> form("#flow-audit-form", service: settings) |> render_change()
    assert changed =~ "data_dir/flow-audit-opnsense.json"
    assert changed =~ "data_dir/flow-audit-alias.json"
    refute changed =~ "flow-audit-leases.json"

    assert view |> form("#flow-audit-form", service: settings) |> render_submit() =~
             "Configuration saved."

    assert {:ok, preview} = Domain.preview_target(context.id)
    [_, audit] = preview["plan"]["services"]
    assert FlowAuditSettings.form_params(audit) == settings

    assert audit["config"] ==
             Map.merge(service(context)["config"], %{
               "lease_source" => "opnsense",
               "response_mode" => "both",
               "history_days" => 30
             })

    assert view |> form("#flow-audit-form", service: params) |> render_submit() =~
             "Configuration saved."

    assert {:ok, preview} = Domain.preview_target(context.id)
    assert List.last(preview["plan"]["services"])["config"] == service(context)["config"]
  end

  test "the live editor saves and revises a stopped draft separately from DNS", context do
    {:ok, view, _} = live(build_conn(), "/server/#{context.id}/flow-audit")

    params =
      FlowAuditSettings.form_params(service(context)) |> Map.put("desired_state", "stopped")

    assert view |> form("#flow-audit-form", service: params) |> render_submit() =~
             "Configuration saved."

    refute has_element?(view, "#flow-audit-run-toggle")

    updated = %{params | "port" => "2056"}

    assert view |> form("#flow-audit-form", service: updated) |> render_submit() =~
             "Configuration saved."

    assert {:ok, preview} = Domain.preview_target(context.id)
    assert [dns, flow] = preview["plan"]["services"]
    assert dns["id"] == context.dns["instance_id"]
    assert flow["desired_state"] == "stopped"
    assert flow["config"]["port"] == 2056
    assert {:error, %{code: "not_found"}} = Domain.get_target(context.id)
  end

  test "the live editor and API preserve optional alert thresholds and lease source", context do
    params = FlowAuditSettings.form_params(service(context))
    assert params["lease_source"] == "disabled"
    assert params["quiet_start_utc"] == "0"
    assert params["quiet_end_utc"] == "6"
    assert params["upload_threshold_bytes"] == "10485760"
    assert params["upload_ratio"] == "8"

    settings = %{
      params
      | "lease_source" => "local",
        "upload_threshold_bytes" => "25000000",
        "upload_ratio" => "10",
        "quiet_start_utc" => "22",
        "quiet_end_utc" => "5",
        "exclude_peers" => "192.0.2.0/24\n2001:db8::/32"
    }

    {:ok, view, _} = live(build_conn(), "/server/#{context.id}/flow-audit")

    assert view |> form("#flow-audit-form", service: settings) |> render_submit() =~
             "Configuration saved."

    assert {:ok, preview} =
             ApplicationAPI.query(context.caller, "worker_target_preview", %{
               "worker_id" => context.id
             })

    [_, flow] = preview["plan"]["services"]
    assert FlowAuditSettings.form_params(flow) == settings
    assert flow["config"]["quiet_start_utc"] == 22
    assert flow["config"]["upload_ratio"] == 10

    assert {:ok, _} =
             ApplicationAPI.command(
               context.caller,
               "worker_target_publish",
               %{
                 "worker_id" => context.id,
                 "expected_revision" => preview["worker_revision"]
               },
               key()
             )

    assert {:ok, exported} = ConfigCompiler.export_target(context.id)
    assert exported["plan"] == preview["plan"]
    assert {:ok, roundtrip} = YellowDog.ConfigSpec.decode(exported["toml"])
    assert roundtrip == exported["plan"]
  end

  test "rejects invalid lease and threshold parameters before saving", context do
    params = FlowAuditSettings.form_params(service(context))

    for {field, value} <- [
          {"lease_source", "/tmp/my-file"},
          {"response_mode", "automatic"},
          {"response_mode", nil},
          {"history_days", "-1"},
          {"history_days", "31"},
          {"history_days", "1.5"},
          {"history_days", []},
          {"upload_threshold_bytes", "0"},
          {"upload_threshold_bytes", "1099511627777"},
          {"upload_ratio", "1"},
          {"upload_ratio", "2.5"},
          {"quiet_start_utc", "24"},
          {"quiet_end_utc", "-1"},
          {"exclude_peers", Enum.join(List.duplicate("192.0.2.1/32", 129), "\n")}
        ] do
      assert {:error, _} = FlowAuditSettings.settings(Map.put(params, field, value))
    end

    invalid = put_in(service(context), ["config", "exclude_peers"], ["not a network"])
    assert {:error, _} = ApplicationAPI.command(context.caller, "service_create", invalid, key())
    assert {:error, %{code: "not_found"}} = Domain.get_target(context.id)
  end

  test "configuration readers cannot access the traffic page", context do
    original = Application.get_env(:yellow_dog_management, :integration, %{})
    on_exit(fn -> Application.put_env(:yellow_dog_management, :integration, original) end)

    Application.put_env(:yellow_dog_management, :integration, %{
      IntegrationSettings.get()
      | allowed_scopes: ["config:read"]
    })

    {:ok, view, html} = live(build_conn(), "/server/#{context.id}/services")
    refute html =~ "View traffic"
    send(view.pid, {:flow_alerts, context.id, 1})
    refute has_element?(view, "#flow-alert-notification")
    response = get(build_conn(), "/server/#{context.id}/flow-audit")
    assert response.status in [302, 403]
    refute response.resp_body =~ "flow-audit-summary"
  end

  test "the channel requires an applied running target, isolates summaries and rejects malformed snapshots",
       %{id: id, caller: caller} = context do
    {socket, report, target} = connect_worker(context, service(context))
    payload = DomainFixtures.flow_sample(target, "flow_audit")
    assert_invalid(socket, payload)

    ref = push(socket, "report", Map.put(report, "rows", payload["rows"]))
    assert_reply ref, :error, %{"code" => "invalid_report"}
    ref = push(socket, "report", %{report | "capabilities" => ["dns"]})
    assert_reply ref, :error, %{"code" => "invalid_report"}
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}

    [row] = payload["rows"]
    # This published configuration has no lease source.
    assert_invalid(socket, DomainFixtures.flow_sample_v2(target, "flow_audit"))

    for invalid <- [
          Map.put(payload, "worker_id", id),
          %{payload | "service_id" => "dns"},
          %{payload | "version" => 2},
          %{payload | "revision" => 2},
          %{payload | "dropped" => -1},
          %{payload | "captured_at_ms" => payload["captured_at_ms"] - 61_000},
          %{payload | "rows" => [Map.put(row, "packet", "secret")]},
          %{payload | "rows" => [%{row | "peer" => "not-an-ip"}]},
          %{payload | "rows" => [%{row | "domains" => ["a", "b", "c", "d"]}]},
          %{payload | "rows" => List.duplicate(row, 33)}
        ],
        do: assert_invalid(socket, invalid)

    assert :unauthorized =
             FlowAudit.accept(id, "revoked", {target["revision"], "flow_audit"}, payload)

    ref = push(socket, "flow_audit", payload)
    assert_reply ref, :ok, %{}
    {:ok, worker} = Domain.get_worker(id)
    assert worker["reported_services"] == report["services"]
    assert FlowAudit.snapshot(caller, worker).rows == [row]
    refute inspect(FlowAudit.snapshot(caller, worker)) =~ "cdn.example.test"
    refute FlowAudit.snapshot(%{caller | scopes: ["config:read"]}, worker)
    refute FlowAudit.snapshot(%{caller | scopes: ["audit:read"]}, worker)
    refute FlowAudit.snapshot(caller, %{worker | "id" => Ecto.UUID.generate()})
    refute FlowAudit.snapshot(caller, %{worker | "connection_status" => "offline"})
    refute Jason.encode!(Domain.list_audit()) =~ "cdn.example.test"

    {:ok, view, html} = live(build_conn(), "/server/#{id}/flow-audit")
    assert html =~ "cdn.example.test"
    assert html =~ "10.1.0.1"
    refute get(build_conn(), "/server/#{id}/services").resp_body =~ "cdn.example.test"

    stale = %{payload | "captured_at_ms" => payload["captured_at_ms"] - 1_000, "rows" => []}
    ref = push(socket, "flow_audit", stale)
    assert_reply ref, :ok, %{}
    assert FlowAudit.snapshot(caller, worker).rows == [row]

    {:ok, operator, _} = live(build_conn(), "/server/#{id}/flow-audit")
    assert operator |> element("#flow-audit-run-toggle") |> render_click() =~ "Start Flow Audit"
    assert {:ok, stopped} = Domain.get_target(id)
    assert [dns, audit] = stopped["plan"]["services"]
    assert dns == hd(target["plan"]["services"])
    assert audit["desired_state"] == "stopped"

    refute FlowAudit.snapshot(caller, worker)
    send(view.pid, :refresh_connection)
    refute render(view) =~ "cdn.example.test"
    assert_invalid(socket, payload)
  end

  test "v2 signals are bounded, ephemeral, restricted to audit readers and change with DNS health",
       context do
    attrs = put_in(service(context), ["config", "lease_source"], "local")
    {socket, report, target} = connect_worker(context, attrs)
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}
    sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
    ref = push(socket, "flow_audit", sample)
    assert_reply ref, :ok, %{}

    assert {:ok, worker} = Domain.get_worker(context.id)
    assert worker["reported_services"] == report["services"]
    snapshot = FlowAudit.snapshot(context.caller, worker)
    assert snapshot.alerts == sample["alerts"]
    assert [] == FlowAlerts.recent(context.caller, context.id)
    refute inspect(snapshot) =~ "dhcp-0123456789abcdef"
    refute FlowAudit.snapshot(%{context.caller | scopes: ["config:read"]}, worker)
    refute Jason.encode!(Domain.list_audit()) =~ "dhcp-0123456789abcdef"

    refute get(build_conn(), "/server/#{context.id}/services").resp_body =~
             "dhcp-0123456789abcdef"

    {:ok, view, html} = live(build_conn(), "/server/#{context.id}/flow-audit")
    assert has_element?(view, "#flow-audit-alert-rows")
    refute has_element?(view, "#flow-defense-form")
    refute has_element?(view, "#flow-audit-history")
    assert html =~ "Possible DNS bypass"
    assert html =~ "dhcp-0123456789abcdef"
    assert html =~ "3 connections without a matching DNS response"
    assert html =~ "12000000 B up and 50 B down"
    assert html =~ "Possible beaconing"
    assert html =~ "8 TCP connections to port 443"
    assert html =~ "jitter 100 ms"
    assert html =~ "static label"

    degraded = %{
      sample
      | "captured_at_ms" => sample["captured_at_ms"] + 1,
        "dns_status" => "degraded",
        "lease_status" => "unavailable",
        "alerts" => []
    }

    ref = push(socket, "flow_audit", degraded)
    assert_reply ref, :ok, %{}
    send(view.pid, :refresh_connection)
    refreshed = render(view)
    refute refreshed =~ "dhcp-0123456789abcdef"
    assert refreshed =~ "DNS bypass checks are paused"
    assert refreshed =~ "cannot read its DHCP lease source"
  end

  test "enabled history notifies only about new incidents and survives stopping the service",
       %{id: id} = context do
    attrs =
      service(context)
      |> put_in(["config", "lease_source"], "opnsense")
      |> put_in(["config", "history_days"], 7)

    {socket, report, target} = connect_worker(context, attrs)
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}
    {:ok, dashboard, _} = live(build_conn(), "/server/#{id}/dashboard")
    {:ok, audit, _} = live(build_conn(), "/server/#{id}/flow-audit")
    refute has_element?(audit, "#flow-audit-history")

    sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
    ref = push(socket, "flow_audit", sample)
    assert_reply ref, :ok, %{}, 2_000
    assert render(dashboard) =~ "3 new Flow Audit alerts"
    refute render(dashboard) =~ "dhcp-0123456789abcdef"
    assert has_element?(dashboard, "#flow-alert-notification a[href='/server/#{id}/flow-audit']")
    assert render(audit) =~ "3 new Flow Audit alerts"
    history = audit |> element("#flow-audit-history") |> render()
    assert history =~ "dhcp-0123456789abcdef"
    assert history =~ "Revision #{target["revision"]}"
    assert history =~ "8 TCP connections to port 443"
    refute history =~ "cdn.example.test"

    audit |> element("#flow-alert-notification button") |> render_click()
    ref = push(socket, "flow_audit", %{sample | "captured_at_ms" => sample["captured_at_ms"] + 1})
    assert_reply ref, :ok, %{}
    refute has_element?(audit, "#flow-alert-notification")

    audit |> element("#flow-audit-run-toggle") |> render_click()
    refute has_element?(audit, "#flow-audit-alert-rows")
    assert has_element?(audit, "#flow-audit-history")
    assert get(build_conn(), "/server/#{id}/flow-audit").resp_body =~ "dhcp-0123456789abcdef"
  end

  test "history uses the published retention and ignores stale, untrusted and duplicate events",
       %{id: id, caller: caller} = context do
    attrs =
      service(context)
      |> put_in(["config", "lease_source"], "opnsense")
      |> put_in(["config", "history_days"], 1)

    {socket, report, target} = connect_worker(context, attrs)
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}
    :ok = Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, "flow_alerts:" <> id)
    sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
    assert_invalid(socket, Map.put(sample, "history_days", 30))
    assert_invalid(socket, %{sample | "lease_status" => "disabled"})
    assert_invalid(socket, %{sample | "lease_status" => "invalid"})
    assert_invalid(socket, %{sample | "lease_status" => "unavailable"})
    assert_invalid(socket, DomainFixtures.flow_sample(target, "flow_audit"))
    assert [] == FlowAlerts.recent(caller, id)

    ref = push(socket, "flow_audit", sample)
    assert_reply ref, :ok, %{}, 2_000
    assert_receive {:flow_alerts, ^id, 3}
    history = FlowAlerts.recent(caller, id)
    other = hd(sample["alerts"]) |> Map.put("peer", "198.51.100.121")
    stale = %{sample | "alerts" => [other], "captured_at_ms" => sample["captured_at_ms"] - 1}

    for replay <- [sample, stale, %{sample | "alerts" => [other]}] do
      ref = push(socket, "flow_audit", replay)
      assert_reply ref, :ok, %{}, 2_000
    end

    refute_receive {:flow_alerts, ^id, _}
    assert history == FlowAlerts.recent(caller, id)
  end

  test "DNS and alias blocks require a current, one-time review and a second review to revoke",
       %{id: id} = context do
    {view, caller, _, _} = defense_view(context, "both")
    assert has_element?(view, "#flow-defense-form option[value='alias:192.0.2.4']")
    assert has_element?(view, "#flow-defense-form option[value='alias:2001:db8:1::2']")
    assert [] == FlowPolicies.list(caller, id)

    html = preview_block(view, "dns:cdn.example.test", "15")
    assert html =~ "NXDOMAIN"
    assert html =~ "Scheduled expiry"
    assert html =~ "all clients"
    assert has_element?(view, "#flow-defense-review", "cdn.example.test")
    refute has_element?(view, "#flow-defense-form")
    assert [] == FlowPolicies.list(caller, id)
    old = confirmation_nonce(view)
    view |> element("#flow-defense-cancel") |> render_click()
    refute has_element?(view, "#flow-defense-review")
    render_click(view, "flow_defense:confirm", %{"nonce" => old})
    assert [] == FlowPolicies.list(caller, id)

    assert preview_block(view, "alias:192.0.2.31", "5") =~ "firewall rules"
    render_click(view, "flow_defense:confirm", %{"nonce" => old})
    assert [] == FlowPolicies.list(caller, id)

    nonce = confirmation_nonce(view)

    render_click(view, "flow_defense:confirm", %{
      "nonce" => nonce,
      "target" => "192.0.2.100",
      "minutes" => "60"
    })

    assert has_element?(view, "#flow-defense-policies", "Pending Worker confirmation")

    assert [%{kind: "alias", target: "192.0.2.31", id: policy_id, expires_at_ms: expiry}] =
             FlowPolicies.list(caller, id)

    assert (expiry - System.system_time(:millisecond)) in 270_000..300_000
    render_click(view, "flow_defense:confirm", %{"nonce" => nonce})
    assert [%{id: ^policy_id}] = FlowPolicies.list(caller, id)

    view |> element("#flow-defense-revoke-#{policy_id}") |> render_click()
    assert has_element?(view, "#flow-defense-confirm", "Confirm revocation")
    assert [%{revoked_at_ms: nil}] = FlowPolicies.list(caller, id)
    view |> element("#flow-defense-confirm") |> render_click()
    assert [%{revoked_at_ms: revoked}] = FlowPolicies.list(caller, id)
    assert is_integer(revoked)
    refute has_element?(view, "#flow-defense-revoke-#{policy_id}")
    assert has_element?(view, "#flow-defense-policies", "Removal pending")
    refute has_element?(view, "#flow-defense-form option[value='alias:192.0.2.31']")

    preview_block(view, "dns:cdn.example.test", "60")
    view |> element("#flow-defense-confirm") |> render_click()

    assert %{id: dns_id, target: "cdn.example.test"} =
             Enum.find(FlowPolicies.list(caller, id), &(&1.kind == "dns"))

    assert {:ok, _, scope} = FlowPolicies.dispatch(id, context.token)
    assert {:ok, %{"token" => rotated}} = WorkerConnections.rotate(id)
    assert :unauthorized = FlowPolicies.dispatch(id, context.token)
    assert :idle = FlowPolicies.dispatch(id, rotated)
    status = %{"nonce" => scope.nonce, "states" => %{dns_id => "applied"}, "clean" => true}
    assert {:error, :unauthorized} = FlowPolicies.acknowledge(id, context.token, scope, status)
    send(view.pid, :refresh_connection)
    assert render(view) =~ "Worker offline"
    refute has_element?(view, "#flow-defense-form")
    view |> element("#flow-defense-revoke-#{dns_id}") |> render_click()
    view |> element("#flow-defense-confirm") |> render_click()

    assert Enum.all?(FlowPolicies.list(caller, id), fn policy ->
             is_integer(policy.revoked_at_ms) and policy.status == "removing"
           end)
  end

  test "manual actions use published permissions, current observations and Worker scope",
       context do
    {view, caller, socket, sample} = defense_view(context, "dns")
    refute has_element?(view, "#flow-defense-form option[value='alias:192.0.2.31']")

    for {choice, minutes} <- [
          {"dns:unknown.example.test", "15"},
          {"alias:192.0.2.31", "15"},
          {"dns:cdn.example.test", "0"}
        ] do
      render_submit(view, "flow_defense:preview", %{
        "defense" => %{"choice" => choice, "minutes" => minutes}
      })

      refute has_element?(view, "#flow-defense-confirm")
    end

    preview_block(view, "dns:cdn.example.test", "5")
    old = confirmation_nonce(view)
    render_patch(view, "/server/#{context.id}/services")
    refute has_element?(view, "#flow-defense-review")
    render_patch(view, "/server/#{context.id}/flow-audit")
    render_click(view, "flow_defense:confirm", %{"nonce" => old})
    assert [] == FlowPolicies.list(caller, context.id)

    preview_block(view, "dns:cdn.example.test", "5")
    old = confirmation_nonce(view)

    ref =
      push(socket, "flow_audit", %{
        sample
        | "captured_at_ms" => sample["captured_at_ms"] + 1,
          "rows" => []
      })

    assert_reply ref, :ok, %{}, 2_000
    send(view.pid, :refresh_connection)
    refute has_element?(view, "#flow-defense-confirm")
    render_click(view, "flow_defense:confirm", %{"nonce" => old})
    assert [] == FlowPolicies.list(caller, context.id)
  end

  test "audit readers without administrative rights cannot review or confirm blocks", context do
    {view, caller, _, _} = defense_view(context, "both")
    preview_block(view, "dns:cdn.example.test", "5")
    nonce = confirmation_nonce(view)
    original = Application.get_env(:yellow_dog_management, :integration, %{})
    on_exit(fn -> Application.put_env(:yellow_dog_management, :integration, original) end)

    Application.put_env(:yellow_dog_management, :integration, %{
      IntegrationSettings.get()
      | allowed_scopes: ["config:read", "audit:read"]
    })

    render_click(view, "flow_defense:confirm", %{"nonce" => nonce})
    refute has_element?(view, "#flow-defense-confirm")
    {:ok, reader, _} = live(build_conn(), "/server/#{context.id}/flow-audit")
    assert has_element?(reader, "#flow-audit-rows")
    refute has_element?(reader, "#flow-defense-form")
    Application.put_env(:yellow_dog_management, :integration, original)
    assert [] == FlowPolicies.list(caller, context.id)
  end

  test "only the current batch can confirm alias changes and withdrawal waits for cleanup",
       %{id: id} = context do
    {_, caller, socket, sample} = defense_view(context, "both")
    assert_push "flow_policies", %{"nonce" => initial, "rules" => []}, 2_000
    assert {:ok, review} = FlowPolicies.preview(caller, id, "alias", "192.0.2.31", 5)
    assert :ok = FlowPolicies.confirm(caller, id, review)
    policy_id = review.id
    revision = sample["revision"]

    assert_push "flow_policies",
                %{
                  "worker_id" => ^id,
                  "revision" => ^revision,
                  "nonce" => nonce,
                  "rules" => [%{"id" => ^policy_id, "kind" => "alias", "target" => "192.0.2.31"}]
                },
                2_000

    status = %{"nonce" => nonce, "states" => %{policy_id => "applied"}, "clean" => true}

    for invalid <- [
          %{status | "nonce" => initial},
          %{status | "states" => %{}},
          %{status | "states" => %{key() => "applied"}},
          %{status | "states" => %{policy_id => "revoked"}},
          %{status | "clean" => "true"},
          Map.put(status, "target", "192.0.2.4")
        ] do
      ref = push(socket, "flow_policy_status", invalid)
      assert_reply ref, :error, %{"code" => "invalid_flow_status"}, 2_000
    end

    assert [%{status: "pending"}] = FlowPolicies.list(caller, id)

    for state <- ["failed", "applied", "applied"] do
      ref = push(socket, "flow_policy_status", %{status | "states" => %{policy_id => state}})
      assert_reply ref, :ok, %{}, 2_000
      assert [%{status: ^state}] = FlowPolicies.list(caller, id)
    end

    assert :ok = FlowPolicies.revoke(caller, id, policy_id)
    assert_push "flow_policies", %{"nonce" => removing, "rules" => []}, 2_000
    ref = push(socket, "flow_policy_status", status)
    assert_reply ref, :error, %{"code" => "invalid_flow_status"}, 2_000

    cleanup = %{"nonce" => removing, "states" => %{}, "clean" => false}
    ref = push(socket, "flow_policy_status", cleanup)
    assert_reply ref, :ok, %{}, 2_000
    assert [%{status: "removing"}] = FlowPolicies.list(caller, id)
    assert {:ok, again} = FlowPolicies.preview(caller, id, "alias", "192.0.2.31", 5)
    assert {:error, :duplicate} = FlowPolicies.confirm(caller, id, again)

    ref = push(socket, "flow_policy_status", %{cleanup | "clean" => true})
    assert_reply ref, :ok, %{}, 2_000
    assert [%{status: "revoked"}] = FlowPolicies.list(caller, id)
    assert {:error, :duplicate} = FlowPolicies.confirm(caller, id, review)

    audit = Enum.filter(Domain.list_audit(), &(&1["request"]["id"] == policy_id))

    assert Enum.sort(Enum.map(audit, & &1["operation"])) ==
             ~w(confirm_flow_policy revoke_flow_policy)

    refute Jason.encode!(audit) =~ "192.0.2.31"
  end

  test "expired DNS entries survive retention until an authenticated removal acknowledgement",
       %{id: id, token: token} = context do
    {_, caller, _, _} = defense_view(context, "dns")
    assert {:ok, review} = FlowPolicies.preview(caller, id, "dns", "cdn.example.test", 5)
    assert :ok = FlowPolicies.confirm(caller, id, review)
    assert_push "flow_policies", %{"rules" => [_]}, 2_000
    assert {:ok, _, active} = FlowPolicies.dispatch(id, token)

    status = %{
      "nonce" => active.nonce,
      "states" => %{review.id => "preexisting"},
      "clean" => true
    }

    assert {:error, :invalid} = FlowPolicies.acknowledge(id, token, active, status)

    Repo.get!(FlowPolicies, review.id)
    |> Ecto.Changeset.change(
      issued_at_ms: review.issued_at_ms - 172_800_000,
      expires_at_ms: review.expires_at_ms - 172_800_000
    )
    |> Repo.update!()

    assert {:ok, _} =
             FlowPolicies.acknowledge(id, token, active, %{
               status
               | "states" => %{review.id => "applied"}
             })

    assert Repo.get!(FlowPolicies, review.id).status == "pending"
    assert {:ok, %{"rules" => []}, removal} = FlowPolicies.dispatch(id, token)
    cleanup = %{"nonce" => removal.nonce, "states" => %{}, "clean" => false}
    assert {:error, :unauthorized} = FlowPolicies.acknowledge(id, "invalid", removal, cleanup)
    FlowPolicies.prune()
    assert [%{status: "removing"}] = FlowPolicies.list(caller, id)

    # A gateway cleanup failure does not prevent local DNS withdrawal.
    assert {:ok, _} = FlowPolicies.acknowledge(id, token, removal, cleanup)
    assert [%{status: "expired"}] = FlowPolicies.list(caller, id)
    FlowPolicies.prune()
    assert [] == FlowPolicies.list(caller, id)
  end

  test "signed approvals bind the operator, observed target, expiry and published revision",
       %{id: id, token: token} = context do
    {_, caller, _, _} = defense_view(context, "alias")
    assert {:error, :disabled} = FlowPolicies.preview(caller, id, "dns", "cdn.example.test", 5)
    assert {:ok, review} = FlowPolicies.preview(caller, id, "alias", "192.0.2.31", 5)
    assert {:error, :forbidden} = FlowPolicies.confirm(context.caller, id, review)
    assert {:error, :stale} = FlowPolicies.confirm(%{caller | subject: "other"}, id, review)
    assert {:error, :stale} = FlowPolicies.confirm(caller, id, %{review | target: "192.0.2.4"})

    assert {:error, :stale} =
             FlowPolicies.confirm(caller, id, %{
               review
               | expires_at_ms: review.issued_at_ms + 900_000
             })

    assert [] == FlowPolicies.list(caller, id)
    assert :ok = FlowPolicies.confirm(caller, id, review)
    assert_push "flow_policies", %{"rules" => [_]}, 2_000
    assert {:ok, _, scope} = FlowPolicies.dispatch(id, token)
    assert {:ok, next} = FlowPolicies.preview(caller, id, "alias", "192.0.2.4", 5)
    change_policy(:stop, id)
    assert {:error, :stale} = FlowPolicies.confirm(caller, id, next)

    assert {:ok, %{"revision" => applied, "rules" => []}, cleanup} =
             FlowPolicies.dispatch(id, token)

    assert applied == scope.revision and cleanup.revision != applied
    ack = %{"nonce" => scope.nonce, "states" => %{review.id => "applied"}, "clean" => true}
    assert {:error, :stale} = FlowPolicies.acknowledge(id, token, scope, ack)
    assert [%{status: "removing"}] = FlowPolicies.list(caller, id)

    assert {:ok, _} =
             FlowPolicies.acknowledge(id, token, cleanup, %{
               "nonce" => cleanup.nonce,
               "states" => %{},
               "clean" => true
             })

    assert [%{status: "expired"}] = FlowPolicies.list(caller, id)
  end

  test "a failed application allows withdrawals but suppresses active targets",
       %{id: id} = context do
    {_, caller, socket, _} = defense_view(context, "both")
    assert_push "flow_policies", %{"rules" => []}, 2_000
    assert {:ok, first} = FlowPolicies.preview(caller, id, "alias", "192.0.2.31", 5)
    assert :ok = FlowPolicies.confirm(caller, id, first)
    assert_push "flow_policies", %{"rules" => [_]}, 2_000
    {:ok, target} = Domain.get_target(id)

    report = %{
      "worker_id" => id,
      "capabilities" => ["dns", "flow_audit"],
      "services" => %{"dns" => %{"state" => "running"}, "flow_audit" => %{"state" => "running"}},
      "applied_revision" => target["revision"],
      "applied_digest" => target["digest"],
      "apply_error" => "dns_certificate_reload_failed"
    }

    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}, 2_000
    assert_push "flow_policies", %{"rules" => [], "nonce" => nonce}, 2_000

    ref =
      push(socket, "flow_policy_status", %{"nonce" => nonce, "states" => %{}, "clean" => true})

    assert_reply ref, :ok, %{}, 2_000
    assert [%{status: "failed"}] = FlowPolicies.list(caller, id)
    assert :ok = FlowPolicies.revoke(caller, id, first.id)
    assert_push "flow_policies", %{"rules" => [], "nonce" => withdrawal}, 2_000

    ref =
      push(socket, "flow_policy_status", %{
        "nonce" => withdrawal,
        "states" => %{},
        "clean" => true
      })

    assert_reply ref, :ok, %{}, 2_000
    assert [%{status: "revoked"}] = FlowPolicies.list(caller, id)
  end

  defp defense_view(context, mode) do
    attrs =
      service(context)
      |> put_in(["config", "lease_source"], "local")
      |> put_in(["config", "response_mode"], mode)

    {socket, report, target} = connect_worker(context, attrs)
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}, 2_000
    sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
    ref = push(socket, "flow_audit", sample)
    assert_reply ref, :ok, %{}, 2_000
    {:ok, caller} = Auth.authenticate(Plug.Test.conn(:get, "/"), :ui)
    {:ok, view, _} = live(build_conn(), "/server/#{context.id}/flow-audit")
    {view, caller, socket, sample}
  end

  defp preview_block(view, choice, minutes) do
    view
    |> form("#flow-defense-form", defense: %{choice: choice, minutes: minutes})
    |> render_submit()
  end

  defp confirmation_nonce(view) do
    html = view |> element("#flow-defense-confirm") |> render()
    [_, nonce] = Regex.run(~r/phx-value-nonce="([^"]+)"/, html)
    nonce
  end

  for change <- [:stop, :rotate] do
    @change change
    test "queued alerts are rejected if #{@change} takes effect before persistence",
         %{id: id, caller: caller, token: token} = context do
      attrs =
        service(context)
        |> put_in(["config", "lease_source"], "opnsense")
        |> put_in(["config", "history_days"], 3)

      {socket, report, target} = connect_worker(context, attrs)
      ref = push(socket, "report", report)
      assert_reply ref, :ok, %{}
      sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
      reported = {target["revision"], "flow_audit"}
      :ok = Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, "flow_alerts:" <> id)
      cache = Process.whereis(FlowAudit)
      :ok = :sys.suspend(cache)

      {task, expected} =
        try do
          task = Task.async(fn -> FlowAudit.accept(id, token, reported, sample) end)

          assert Enum.any?(1..200, fn _ ->
                   Process.sleep(5)
                   {:messages, messages} = Process.info(cache, :messages)
                   Enum.any?(messages, &match?({:"$gen_call", _, {:put, ^id, _}}, &1))
                 end)

          {task, change_policy(@change, id)}
        after
          :sys.resume(cache)
        end

      assert Task.await(task) == expected
      refute_receive {:flow_alerts, ^id, _}
      assert [] == FlowAlerts.recent(caller, id)
    end
  end

  defp change_policy(:rotate, id) do
    assert {:ok, _} = WorkerConnections.rotate(id)
    :unauthorized
  end

  defp change_policy(:stop, id) do
    {:ok, worker} = Domain.get_worker(id)
    audit = Enum.find(worker["services"], &(&1["type"] == "flow_audit"))

    mutate("set_service_run_state", %{
      "worker_id" => id,
      "service_id" => audit["id"],
      "expected_revision" => worker["revision"],
      "desired_state" => "stopped"
    })

    :invalid
  end

  test "live patches isolate alert notifications by Worker and ignore queued messages",
       %{id: id} do
    {:ok, second} = WorkerConnections.create("Home")
    other = second["worker"]["id"]
    {:ok, view, _} = live(build_conn(), "/server/#{id}/services")
    broadcast(id, 2)
    assert render(view) =~ "2 new Flow Audit alerts"
    render_patch(view, "/server/#{other}/services")
    broadcast(id, 3)
    send(view.pid, {:flow_alerts, id, 4})
    refute has_element?(view, "#flow-alert-notification")
    broadcast(other, 1)
    assert render(view) =~ "1 new Flow Audit alert for this Worker."
    render_patch(view, "/server/#{id}/dashboard")
    broadcast(id, 2)
    assert render(view) =~ "2 new Flow Audit alerts"
  end

  test "v2 rejects invalid identity, health, window, and unexpected observation fields",
       context do
    attrs = put_in(service(context), ["config", "lease_source"], "local")
    {socket, report, target} = connect_worker(context, attrs)
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}
    sample = DomainFixtures.flow_sample_v2(target, "flow_audit")
    [row] = sample["rows"]
    [dns, upload, beacon] = sample["alerts"]

    paused = put_in(report, ["services", "dns", "state"], "stopped")
    ref = push(socket, "report", paused)
    assert_reply ref, :ok, %{}
    assert_invalid(socket, sample)
    ref = push(socket, "report", report)
    assert_reply ref, :ok, %{}

    for invalid <- [
          Map.put(sample, "packet", "raw"),
          Map.delete(sample, "alerts"),
          %{sample | "lease_status" => "off"},
          %{sample | "lease_status" => "disabled"},
          %{sample | "dns_status" => "warming"},
          %{sample | "dns_status" => "degraded"},
          %{sample | "dns_status" => "unknown"},
          %{sample | "rows" => [Map.delete(row, "identity")]},
          %{sample | "rows" => [%{row | "identity" => "lease"}]},
          %{sample | "rows" => [%{row | "identity" => "ip"}]},
          %{sample | "alerts" => List.duplicate(dns, 25)}
        ],
        do: assert_invalid(socket, invalid)

    for invalid <- [
          Map.put(dns, "mac", "00:11:22:33:44:55"),
          %{dns | "device" => "00:11:22:33:44:55"},
          %{dns | "peer" => nil},
          %{dns | "kind" => "other"},
          %{dns | "observed_at_ms" => sample["captured_at_ms"] - 300_001},
          %{dns | "observed_at_ms" => sample["captured_at_ms"] + 1_000},
          %{dns | "evidence" => %{"connections" => 2}},
          %{dns | "evidence" => %{"connections" => 3, "raw" => "data"}},
          %{upload | "peer" => "192.0.2.4"},
          put_in(upload, ["evidence", "upload_bytes"], -1),
          put_in(upload, ["evidence", "download_bytes"], 18_446_744_073_709_551_616),
          %{beacon | "device" => "2001:0db8::1"},
          put_in(beacon, ["evidence", "port"], 0),
          put_in(beacon, ["evidence", "protocol"], "ssh"),
          put_in(beacon, ["evidence", "connections"], 5),
          put_in(beacon, ["evidence", "interval_ms"], 0),
          put_in(beacon, ["evidence", "jitter_ms"], 0.5)
        ],
        do: assert_invalid(socket, %{sample | "alerts" => [invalid]})

    {:ok, worker} = Domain.get_worker(context.id)
    refute FlowAudit.snapshot(context.caller, worker)
  end

  defp broadcast(id, count) do
    Phoenix.PubSub.broadcast(
      YellowDog.ManagementUI.PubSub,
      "flow_alerts:" <> id,
      {:flow_alerts, id, count}
    )
  end

  defp connect_worker(%{id: id, token: token}, attrs) do
    flow = mutate("create_service", attrs)

    target =
      mutate("confirm_target", %{
        "worker_id" => id,
        "expected_revision" => flow["worker_revision"]
      })

    initial = %{
      "worker_id" => id,
      "capabilities" => ["dns"],
      "services" => %{},
      "applied_revision" => nil,
      "applied_digest" => nil,
      "apply_error" => nil
    }

    {:ok, socket} =
      connect(WorkerSocket, %{"worker_id" => id},
        connect_info: %{uri: URI.parse("https://example.com")}
      )

    {:ok, _, socket} =
      subscribe_and_join(socket, WorkerChannel, "worker:" <> id, %{
        "token" => token,
        "report" => initial
      })

    assert_push "target", _

    report = %{
      initial
      | "capabilities" => ["dns", "flow_audit"],
        "services" => %{"dns" => %{"state" => "running"}, "flow_audit" => %{"state" => "running"}},
        "applied_revision" => target["revision"],
        "applied_digest" => target["digest"]
    }

    {socket, report, target}
  end

  defp assert_invalid(socket, payload) do
    ref = push(socket, "flow_audit", payload)
    assert_reply ref, :error, %{"code" => "invalid_flow_audit"}
  end

  defp service(%{id: id, dns: dns}), do: DomainFixtures.flow_audit(id, dns["worker_revision"])

  defp key, do: Ecto.UUID.generate()

  defp mutate(operation, params) do
    assert {:ok, result} = Domain.mutate(operation, params, "fixture", key())
    result
  end
end
