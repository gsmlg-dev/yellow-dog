defmodule YellowDog.Management.DnsViewDeletionTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias YellowDog.Management.{
    Caller,
    CloudDns,
    DnsView,
    DnsViews,
    Domain,
    DomainFixtures,
    ForwardZone,
    ForwardZones,
    IntegrationSettings,
    Repo,
    Worker,
    Zone
  }

  alias YellowDog.Management.CloudDns.{Binding, Provider}

  @endpoint YellowDog.ManagementUI.Endpoint
  @path "/management/dns/views"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    caller = %Caller{
      issuer: "urn:yellow-dog:trusted-local",
      subject: "view-deletion-test",
      scopes: IntegrationSettings.scopes(),
      source: :ui,
      correlation_id: Ecto.UUID.generate(),
      expires_at: System.system_time(:second) + 600,
      policy_revision: IntegrationSettings.get().policy_revision,
      authentication: :trusted_local
    }

    for id <- ~w(east west other) do
      mutate("create_worker", %{"id" => id, "name" => id})
      mutate("put_service", DomainFixtures.service(id, 1))
    end

    {:ok, view} =
      DnsViews.save_resource(caller, %{"name" => "test-view", "worker_ids" => ~w(east west)})

    %{caller: caller, view: view, id: view["id"]}
  end

  test "an empty View can be removed immediately and fallback is protected", %{id: id} do
    {:ok, page, _} = live(build_conn(), @path)
    refute has_element?(page, "#dns-view-fallback [phx-click=delete]")
    render_click(page, "delete", %{"id" => "fallback"})
    assert has_element?(page, "#dns-view-fallback")
    delete_click(page, id)
    refute has_element?(page, "#dns-view-#{id}")
    refute Repo.get(DnsView, id)
    assert DnsViews.target_views("east") == [DnsViews.fallback()]
  end

  test "forwarding resources require a matching, current second click and support cancellation",
       %{caller: caller, id: id} do
    zone = forward(caller, id)
    {:ok, page, _} = live(build_conn(), @path)
    before = revisions()
    render_click(page, "confirm_delete", %{"id" => id})
    delete_click(page, id)
    assert has_element?(page, "#dns-view-delete-modal[role=dialog]", "test-view")
    assert has_element?(page, "#dns-view-delete-modal", "forward.example.")
    assert Repo.get(ForwardZone, zone.id)
    render_click(page, "confirm_delete", %{"id" => Ecto.UUID.generate()})
    assert Repo.get(DnsView, id)
    page |> element("#dns-view-cancel-delete") |> render_click()
    refute has_element?(page, "#dns-view-delete-modal")
    render_click(page, "confirm_delete", %{"id" => id})
    assert revisions() == before

    delete_click(page, id)
    new_zone = create_zone(id)
    page |> element("#dns-view-confirm-delete") |> render_click()
    assert render(page) =~ "changed"
    assert Repo.get(ForwardZone, zone.id)
    assert {:ok, ^new_zone} = Domain.get_zone(new_zone["id"])
    delete_click(page, id)
    assert has_element?(page, "#dns-view-delete-modal", new_zone["name"])
    page |> element("#dns-view-confirm-delete") |> render_click()
    refute Repo.get(DnsView, id)
    refute Repo.get(ForwardZone, zone.id)
    refute has_element?(page, "#dns-view-delete-modal")
    assert DnsViews.target_views("west") == [DnsViews.fallback()]
    assert ForwardZones.target_zones("east") == []
  end

  test "pending cloud imports alone need confirmation and UI administrator permission",
       %{caller: caller, id: id} do
    provider = Repo.insert!(%Provider{name: "Cloud", kind: "route53", profile: "TEST"})

    assert {:ok, pending} =
             CloudDns.add(caller, %{
               "provider_id" => provider.id,
               "mode" => "import",
               "view_id" => id,
               "remote_id" => "ZEXAMPLE"
             })

    assert {:error, %{code: "forbidden"}} =
             DnsViews.delete_resource(%{caller | scopes: ["data:write"]}, id, 1)

    {:ok, page, _} = live(build_conn(), @path)
    delete_click(page, id)
    assert has_element?(page, "#dns-view-delete-modal", "Pending cloud imports")
    assert Repo.get(Binding, pending.id)
    page |> element("#dns-view-confirm-delete") |> render_click()
    refute Repo.get(Binding, pending.id)
    assert Repo.get(Provider, provider.id)
  end

  test "a deleted zone only requires review if it still has a cloud link", %{
    caller: caller,
    id: id
  } do
    zone = mutate("create_zone", Map.put(DomainFixtures.zone(), "view_id", id))
    zone_id = zone["id"]
    version = mutate("confirm_zone", %{"id" => zone_id, "expected_revision" => 1})
    provider = Repo.insert!(%Provider{name: "Cloud", kind: "route53", profile: "TEST"})
    link = Repo.insert!(%Binding{provider_id: provider.id, zone_id: zone_id, remote_id: "ZOLD"})
    mutate("delete_zone", %{"id" => zone_id, "expected_revision" => 1})

    assert {:error, %{details: %{"deletion" => review}}} =
             DnsViews.delete_resource(caller, id, 1)

    assert review["zones"] == []
    assert review["cloud_bindings"] == 1
    assert Repo.get(Binding, link.id)
    assert {:ok, _} = DnsViews.delete_resource(caller, id, 1, review["token"])
    refute Repo.get(Binding, link.id)
    assert Repo.get!(Zone, zone_id).revision == 2
    assert [^version] = Domain.list_versions(zone_id)
  end

  test "a removed test zone does not block direct deletion or return in fallback", %{
    caller: caller,
    id: id
  } do
    zone = mutate("create_zone", Map.put(DomainFixtures.zone(), "view_id", id))
    mutate("delete_zone", %{"id" => zone["id"], "expected_revision" => 1})
    assert {:ok, _} = DnsViews.delete_resource(caller, id, 1)
    assert {:error, %{code: "not_found"}} = Domain.get_zone(zone["id"])
    assert Repo.get!(Zone, zone["id"]).revision == 2
  end

  test "confirmation removes local resources atomically and preserves confirmed history",
       %{caller: caller, id: id} do
    fallback = mutate("create_zone", DomainFixtures.zone())
    zone = create_zone(id)
    zone_id = zone["id"]
    [version] = Domain.list_versions(zone_id)
    provider = Repo.insert!(%Provider{name: "Cloud", kind: "route53", profile: "TEST"})
    link = Repo.insert!(%Binding{provider_id: provider.id, zone_id: zone_id, remote_id: "ZBOUND"})

    keep =
      Repo.insert!(%Binding{
        provider_id: provider.id,
        zone_id: fallback["id"],
        remote_id: "ZKEEP"
      })

    forward = forward(caller, id)
    old = publish("east")
    before = revisions()

    assert {:error, %{code: "conflict", details: %{"deletion" => preview}}} =
             DnsViews.delete_resource(caller, id, 1)

    assert preview["cloud_bindings"] == 1
    assert preview["assignments"] == 3

    assert {:error, %{code: "revision_conflict"}} =
             DnsViews.delete_resource(caller, id, 1, "stale")

    assert {:error, %{code: "forbidden"}} =
             DnsViews.delete_resource(%{caller | scopes: []}, id, 1, preview["token"])

    assert revisions() == before
    assert {:ok, ^zone} = Domain.get_zone(zone_id)
    assert {:ok, _} = DnsViews.delete_resource(caller, id, 1, preview["token"])
    refute Repo.get(DnsView, id)
    refute Repo.get(ForwardZone, forward.id)
    refute Repo.get(Binding, link.id)
    assert Repo.get(Binding, keep.id)
    assert Repo.get!(Zone, zone_id).deleted_at
    assert {:ok, ^fallback} = Domain.get_zone(fallback["id"])
    assert [^version] = Domain.list_versions(zone_id)
    assert {:ok, current} = Domain.get_target("east")
    assert current["digest"] == old["digest"]
    assert current["plan"] == old["plan"]
    assert revisions() == %{before | "east" => before["east"] + 1, "west" => before["west"] + 1}

    for worker <- ~w(east west) do
      assert [] = Domain.list_assignments(worker)

      assert {:ok, %{"plan" => %{"resources" => [], "services" => [service]}}} =
               Domain.preview_target(worker)

      assert service["config"]["views"] == [DnsViews.fallback()]
      assert service["config"]["forward_zones"] == []
    end
  end

  test "the service page reviews a single-Worker View and directs shared deletion to Management",
       %{caller: caller, id: shared_id} do
    [service] = Domain.list_services("east")
    scope = %{"worker_id" => "east", "service_id" => service["id"]}
    single = mutate("create_dns_view", Map.put(scope, "name", "single"))
    zone = forward(caller, single["id"])
    {:ok, page, _} = live(build_conn(), "/server/east/dns/views/#{service["id"]}")
    delete_click(page, shared_id)

    assert has_element?(
             page,
             "#dns-view-delete-modal a[href='/management/dns/views#dns-view-#{shared_id}']"
           )

    refute has_element?(page, "#dns-view-confirm-delete")
    page |> element("#dns-view-cancel-delete") |> render_click()
    delete_click(page, single["id"])
    assert has_element?(page, "#dns-view-delete-modal", zone.name)
    page |> element("#dns-view-confirm-delete") |> render_click()
    refute Repo.get(DnsView, single["id"])
    refute Repo.get(ForwardZone, zone.id)
    assert Repo.get(DnsView, shared_id)
  end

  test "a change to a reviewed forwarding zone invalidates the confirmation", %{
    caller: caller,
    id: id
  } do
    zone = forward(caller, id)

    assert {:error, %{details: %{"deletion" => preview}}} =
             DnsViews.delete_resource(caller, id, 1)

    assert {:ok, edited} =
             ForwardZones.update(caller, zone.id, zone.revision, %{
               "name" => zone.name,
               "worker_ids" => ["west"],
               "forwarders" => [%{"address" => "192.0.2.2", "port" => 53}]
             })

    assert {:error, %{code: "revision_conflict"}} =
             DnsViews.delete_resource(caller, id, 1, preview["token"])

    assert Repo.get!(ForwardZone, zone.id).revision == edited.revision
    assert Repo.get(DnsView, id)
  end

  test "a service command only removes reviewed children and can be replayed", %{caller: caller} do
    [service] = Domain.list_services("east")
    scope = %{"worker_id" => "east", "service_id" => service["id"]}
    single = mutate("create_dns_view", Map.put(scope, "name", "single"))
    zone = forward(caller, single["id"])
    request = Map.merge(scope, %{"id" => single["id"], "expected_revision" => 1})

    assert {:error, %{code: "conflict", details: %{"deletion" => review}}} =
             Domain.mutate("delete_dns_view", request, "test", Ecto.UUID.generate())

    assert Repo.get(ForwardZone, zone.id)
    confirmed = Map.put(request, "deletion_token", review["token"])
    key = Ecto.UUID.generate()
    assert {:ok, ^single} = Domain.mutate("delete_dns_view", confirmed, "test", key)
    before = revisions()
    assert {:ok, ^single} = Domain.mutate("delete_dns_view", confirmed, "test", key)
    assert revisions() == before
    refute Repo.get(ForwardZone, zone.id)
  end

  defp delete_click(page, id),
    do: page |> element("#dns-view-#{id} [phx-click=delete]") |> render_click()

  defp forward(caller, id) do
    {:ok, zone} =
      ForwardZones.create(caller, %{
        "name" => "forward.example.",
        "view_id" => id,
        "worker_ids" => ["east"],
        "forwarders" => [%{"address" => "192.0.2.1", "port" => 53}]
      })

    zone
  end

  defp create_zone(id) do
    mutate(
      "create_zone",
      Map.merge(DomainFixtures.zone(), %{
        "view_id" => id,
        "worker_ids" => ~w(east west)
      })
    )
  end

  defp publish(id),
    do: mutate("confirm_target", %{"worker_id" => id, "expected_revision" => revisions()[id]})

  defp revisions, do: Map.new(Repo.all(Worker), &{&1.id, &1.revision})

  defp mutate(operation, params) do
    assert {:ok, value} = Domain.mutate(operation, params, "test", Ecto.UUID.generate())
    value
  end
end
