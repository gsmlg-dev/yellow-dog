defmodule YellowDog.Management.ZoneSettingsLiveTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias YellowDog.Management.{
    Audit,
    DnsViews,
    Domain,
    DomainFixtures,
    Idempotency,
    Repo,
    Rrset,
    Target,
    ZoneSettings
  }

  alias YellowDog.ManagementUI.Commands
  @endpoint YellowDog.ManagementUI.Endpoint
  @path "/management/dns/views/fallback/zones"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    %{conn: build_conn(), zone: mutate("create_zone", DomainFixtures.zone())}
  end

  test "settings only edit metadata and Worker membership, Records owns individual rows",
       %{conn: conn, zone: zone} do
    worker("one")
    base = "#{@path}/#{zone["id"]}"
    {:ok, list, _} = live(conn, @path)
    assert has_element?(list, "#zone-#{zone["id"]}", "Local")
    assert has_element?(list, "#zone-#{zone["id"]} a[href='#{base}/records']", zone["name"])
    list |> element("#zone-#{zone["id"]} a[title='Edit zone']") |> render_click()
    assert_patch(list, base <> "/edit")
    assert has_element?(list, "#zone-settings-form")
    refute has_element?(list, "#zone-form")
    refute has_element?(list, "[name^='zone[records]']")
    refute render(list) =~ "192.0.2.10"
    assert has_element?(list, "#zone-default-ttl[value='300']")
    assert has_element?(list, "#zone-cloud-sync")
    before = Repo.all(Rrset) |> Enum.sort_by(& &1.id)

    list
    |> form("#zone-settings-form", settings: %{default_ttl: "900", worker_ids: ["one"]})
    |> render_submit()

    assert render(list) =~ "Zone settings saved"
    assert {:ok, ^zone} = Domain.get_zone(zone["id"])
    assert Repo.all(Rrset) |> Enum.sort_by(& &1.id) == before
    assert [%{"zone_id" => id, "version" => 1}] = Domain.list_assignments("one")
    assert id == zone["id"]
    assert Repo.all(Target) == []
    {:ok, fresh, _} = live(conn, base <> "/edit")
    assert has_element?(fresh, "#zone-default-ttl[value='900']")
    assert has_element?(fresh, "#zone-settings-form input[value='one'][checked]")
    refute render(fresh) =~ "192.0.2.10"
    {:ok, records, _} = live(conn, base <> "/records")
    assert has_element?(records, "#data-grid-dns-records #records-table")
    records |> element("a", "New Record") |> render_click()
    assert has_element?(records, "#record-form input[name='record[ttl]'][value='900']")
    records |> form("#record-form", record: %{type: "TXT"}) |> render_change()
    assert has_element?(records, "#record-form input[name='record[ttl]'][value='900']")
    {:ok, existing, _} = live(conn, base <> "/records/0/edit")
    assert has_element?(existing, "#record-form input[name='record[ttl]'][value='300']")
  end

  test "selection is page scoped and batch edits preserve old pins and unselected zones",
       %{conn: conn, zone: zone} do
    worker("one")
    worker("two")
    other = mutate("create_zone", DomainFixtures.zone("other.test."))
    untouched = mutate("create_zone", DomainFixtures.zone("untouched.test."))
    {:ok, view, _} = live(conn, @path <> "?page_size=2")
    assert has_element?(view, "#zone-bulk-assign[disabled]")
    view |> element("#zone-select-all") |> render_click()
    assert has_element?(view, "#zone-selected-count", "2 selected")
    view |> element("#zone-bulk-assign") |> render_click()

    view
    |> form("#zone-workers-form", settings: %{mode: "add", worker_ids: ["one"]})
    |> render_submit()

    assert render(view) =~ "Worker assignments saved"
    assert {:ok, %{"revision" => 3}} = Domain.get_worker("one")
    audit = Repo.get_by!(Audit, operation: "save_zone_settings")
    assert audit.request == %{"mode" => "add"}
    assert audit.result == %{"zone_ids" => [zone["id"], other["id"]], "worker_ids" => ["one"]}

    assert Enum.sort(Enum.map(Domain.list_assignments("one"), & &1["zone_id"])) ==
             Enum.sort([zone["id"], other["id"]])

    assert Domain.list_versions(untouched["id"]) == []

    mutate(
      "update_zone",
      Map.merge(DomainFixtures.zone(), %{"id" => zone["id"], "expected_revision" => 1})
    )

    mutate("confirm_zone", %{"id" => zone["id"], "expected_revision" => 2})

    view |> element("#zone-select-all") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()

    view
    |> form("#zone-workers-form", settings: %{mode: "add", worker_ids: ["two"]})
    |> render_submit()

    assert assignment("one", zone)["version"] == 1
    assert assignment("two", zone)["version"] == 2
    view |> element("#zone-select-#{other["id"]}") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()

    view
    |> form("#zone-workers-form", settings: %{mode: "replace", worker_ids: ["two"]})
    |> render_submit()

    refute assignment("one", other)
    assert assignment("two", other)
    assert assignment("one", zone)
    view |> element("#zone-select-all") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()

    view
    |> form("#zone-workers-form", settings: %{mode: "remove", worker_ids: ["two"]})
    |> render_submit()

    assert Domain.list_assignments("two") == []
    assert Repo.all(Target) == []

    view |> element("#zone-select-all") |> render_click()
    view |> form("#zones-filter-form", filter: %{name: "untouched"}) |> render_change()
    assert has_element?(view, "#zone-bulk-assign[disabled]")
    refute has_element?(view, "#zone-select-#{untouched["id"]}[checked]")
  end

  test "a stale settings form cannot revert a concurrent TTL or modify existing records",
       %{conn: conn, zone: zone} do
    path = "#{@path}/#{zone["id"]}"
    {:ok, first, _} = live(conn, path <> "/edit")
    {:ok, second, _} = live(conn, path <> "/edit")

    for invalid <- ["-1", "2147483648", "1.3", ""] do
      first |> form("#zone-settings-form", settings: %{default_ttl: invalid}) |> render_submit()
      assert has_element?(first, "#zone-settings-error", "Default TTL must be an integer")
      assert ZoneSettings.default_ttl(zone["id"]) == 300
    end

    first |> form("#zone-settings-form", settings: %{default_ttl: "0"}) |> render_submit()
    assert ZoneSettings.default_ttl(zone["id"]) == 0
    second |> form("#zone-settings-form", settings: %{default_ttl: "120"}) |> render_submit()
    assert has_element?(second, "#zone-settings-error", "Reload")
    assert has_element?(second, "#zone-default-ttl[value='120']")
    second |> element("[phx-click='reload_settings']") |> render_click()
    assert has_element?(second, "#zone-default-ttl[value='0']")
    assert {:ok, ^zone} = Domain.get_zone(zone["id"])
    assert Domain.list_versions(zone["id"]) == []

    {:ok, bulk, _} = live(conn, path <> "/records/bulk")

    input =
      Jason.encode!([
        %{name: "a.example.test.", type: "A", data: %{address: "192.0.2.21"}},
        %{name: "b.example.test.", type: "A", ttl: 240, data: %{address: "192.0.2.22"}}
      ])

    bulk |> form("#bulk-record-form", bulk: %{records: input}) |> render_change()
    assert has_element?(bulk, "#bulk-record-preview-table")
    assert {:ok, ^zone} = Domain.get_zone(zone["id"])
    bulk |> form("#bulk-record-form", bulk: %{records: input}) |> render_submit()
    assert {:ok, saved} = Domain.get_zone(zone["id"])
    assert Enum.find(saved["records"], &(&1["name"] == "a.example.test."))["ttl"] == 0
    assert Enum.find(saved["records"], &(&1["name"] == "b.example.test."))["ttl"] == 240
    assert (saved["records"] -- zone["records"]) |> length() == 2
  end

  test "cancel and concurrent changes leave the whole selection unassigned",
       %{conn: conn, zone: zone} do
    worker("one")
    other = mutate("create_zone", DomainFixtures.zone("other.test."))
    {:ok, view, _} = live(conn, @path)
    view |> element("#zone-select-all") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()
    view |> form("#zone-workers-form", settings: %{worker_ids: ["one"]}) |> render_change()
    view |> element("#zone-workers-dialog [phx-click=cancel_bulk]") |> render_click()
    assert has_element?(view, "#zone-selected-count", "2 selected")
    assert Domain.list_assignments("one") == []
    view |> element("#zone-bulk-assign") |> render_click()
    refute has_element?(view, "#zone-workers-form input[value=one][checked]")

    mutate(
      "update_zone",
      Map.merge(DomainFixtures.zone(), %{"id" => zone["id"], "expected_revision" => 1})
    )

    submit_workers(view, "one")
    assert has_element?(view, "#zone-settings-error", "Reload")
    assert Domain.list_assignments("one") == []
    view |> element("#zone-workers-dialog [phx-click=cancel_bulk]") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()
    mutate("update_worker", %{"id" => "one", "name" => "Renamed", "expected_revision" => 2})
    submit_workers(view, "one")
    assert has_element?(view, "#zone-settings-error", "Worker revision changed")
    assert Domain.list_assignments("one") == []
    for item <- [zone, other], do: assert(Domain.list_versions(item["id"]) == [])
    assert Repo.all(Target) == []
  end

  test "a database failure on the second zone rolls back both versions, assignments and Worker revision",
       %{conn: conn, zone: zone} do
    worker("one")
    other = mutate("create_zone", DomainFixtures.zone("second.test."))

    Repo.query!("""
    CREATE FUNCTION pg_temp.reject_second_assignment() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF EXISTS (SELECT 1 FROM management_assignments) THEN
        RAISE EXCEPTION 'fixture rejects second assignment' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END $$
    """)

    Repo.query!(
      "CREATE TRIGGER fixture_reject_second BEFORE INSERT ON management_assignments FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_second_assignment()"
    )

    {:ok, view, _} = live(conn, @path)
    view |> element("#zone-select-all") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()
    submit_workers(view, "one")
    assert has_element?(view, "#zone-settings-error", "Database constraint")
    assert has_element?(view, "#zone-workers-form input[value=one][checked]")
    receipts = Repo.aggregate(Idempotency, :count)
    audits = Repo.aggregate(Audit, :count)
    submit_workers(view, "one")
    assert Repo.aggregate(Idempotency, :count) == receipts
    assert Repo.aggregate(Audit, :count) == audits
    assert {:ok, %{"revision" => 2, "assignments" => []}} = Domain.get_worker("one")
    for item <- [zone, other], do: assert(Domain.list_versions(item["id"]) == [])
    assert Repo.all(Target) == []
  end

  test "a View limits both selected zones and eligible Workers, even on a forged submission",
       %{conn: conn, zone: fallback} do
    worker("member")
    worker("outside")
    {:ok, list, _} = live(conn, @path)
    caller = :sys.get_state(list.pid).socket.assigns.caller

    {:ok, parent} =
      DnsViews.save_resource(caller, %{"name" => "office", "worker_ids" => ["member"]})

    local = mutate("create_zone", Map.put(DomainFixtures.zone(), "view_id", parent["id"]))

    assert {:error, %{code: "not_found"}} =
             ZoneSettings.load(caller, parent["id"], [local["id"], fallback["id"]])

    {:ok, view, _} = live(conn, "/management/dns/views/#{parent["id"]}/zones")
    render_click(view, "select_zone", %{"id" => fallback["id"]})
    assert has_element?(view, "#zone-bulk-assign[disabled]")
    view |> element("#zone-select-all") |> render_click()
    view |> element("#zone-bulk-assign") |> render_click()
    assert has_element?(view, "#zone-workers-form input[value=member]")
    refute has_element?(view, "#zone-workers-form input[value=outside]")

    view
    |> form("#zone-workers-form")
    |> render_submit(%{"settings" => %{"worker_ids" => ["outside"]}})

    assert has_element?(view, "#zone-settings-error")
    assert Domain.list_assignments("outside") == []
    submit_workers(view, "member")
    assert assignment("member", local)
    refute assignment("member", fallback)
    assert Domain.list_versions(fallback["id"]) == []
  end

  test "a data editor can change TTL and Workers without admin rights, with one receipt per intent",
       %{conn: conn, zone: zone} do
    worker("one")
    {:ok, view, _} = live(conn, @path)
    socket = :sys.get_state(view.pid).socket
    editor = %{socket.assigns.caller | scopes: ["config:read", "data:write"]}
    socket = %{socket | assigns: %{socket.assigns | caller: editor}}
    {:ok, snapshot} = ZoneSettings.load(editor, "fallback", [zone["id"]])
    refute snapshot.cloud_admin?

    params = %{
      "view_id" => "fallback",
      "zone_ids" => [zone["id"]],
      "expected_token" => snapshot.token,
      "mode" => "replace",
      "worker_ids" => ["one"],
      "expected_worker_revisions" => %{"one" => 2},
      "settings" => %{"default_ttl" => 450, "cloud_sync" => false}
    }

    denied = put_in(params, ["settings", "cloud_sync"], true)

    assert {:error, %{code: "forbidden"}} =
             Commands.command(socket, "save_zone_settings", denied, Ecto.UUID.generate())

    assert ZoneSettings.default_ttl(zone["id"]) == 300
    assert Domain.list_versions(zone["id"]) == []
    key = Ecto.UUID.generate()
    assert {:ok, result} = Commands.command(socket, "save_zone_settings", params, key)
    receipts = Repo.aggregate(Idempotency, :count)
    assert {:ok, ^result} = Commands.command(socket, "save_zone_settings", params, key)
    assert Repo.aggregate(Idempotency, :count) == receipts
    assert ZoneSettings.default_ttl(zone["id"]) == 450
    assert assignment("one", zone)["version"] == 1
    assert {:ok, %{"revision" => 3}} = Domain.get_worker("one")
    read_only = put_in(socket.assigns.caller.scopes, ["config:read"])

    assert {:error, %{code: "forbidden"}} =
             Commands.command(read_only, "save_zone_settings", params, key)

    {:ok, edit, _} = live(conn, "#{@path}/#{zone["id"]}/edit")
    edit |> form("#zone-settings-form", settings: %{worker_ids: []}) |> render_submit()
    assert Domain.list_assignments("one") == []
    assert length(Domain.list_versions(zone["id"])) == 1
    assert Repo.all(Target) == []
  end

  defp submit_workers(view, id),
    do:
      view
      |> form("#zone-workers-form", settings: %{mode: "add", worker_ids: [id]})
      |> render_submit()

  defp assignment(worker, zone),
    do: Enum.find(Domain.list_assignments(worker), &(&1["zone_id"] == zone["id"]))

  defp worker(id) do
    mutate("create_worker", %{"id" => id, "name" => id})
    mutate("put_service", DomainFixtures.service(id, 1, "stopped"))
  end

  defp mutate(operation, params) do
    assert {:ok, result} = Domain.mutate(operation, params, "operator", Ecto.UUID.generate())
    result
  end
end
