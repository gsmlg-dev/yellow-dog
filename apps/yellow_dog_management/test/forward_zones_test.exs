defmodule YellowDog.Management.ForwardZonesTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias YellowDog.Management.{
    Caller,
    DnsViews,
    Domain,
    DomainFixtures,
    ForwardZones,
    IntegrationSettings,
    Repo,
    Worker
  }

  @endpoint YellowDog.ManagementUI.Endpoint
  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    caller = %Caller{
      issuer: "urn:yellow-dog:trusted-local",
      subject: "forward-zones-test",
      scopes: IntegrationSettings.scopes(),
      source: :ui,
      correlation_id: Ecto.UUID.generate(),
      expires_at: System.system_time(:second) + 600,
      policy_revision: IntegrationSettings.get().policy_revision,
      authentication: :trusted_local
    }

    for {id, name} <- [{"east", "East Worker"}, {"west", "West Worker"}, {"lab", "Lab Worker"}] do
      Repo.insert!(%Worker{id: id, name: name})
    end

    %{caller: caller}
  end

  test "operator creates a shared recursive View and forwarding suffix once with an audited receipt",
       %{caller: caller} do
    for id <- ~w(east west) do
      assert {:ok, _} =
               Domain.mutate(
                 "put_service",
                 DomainFixtures.service(id, 1),
                 "operator",
                 Ecto.UUID.generate()
               )
    end

    rules = [
      %{"action" => "allow", "kind" => "networks", "networks" => ["192.0.2.0/24"]},
      %{"action" => "deny", "kind" => "any"}
    ]

    attrs = %{
      "name" => "vpn",
      "worker_ids" => ["east", "west"],
      "client_rules" => rules,
      "recursion_enabled" => true
    }

    view_key = Ecto.UUID.generate()
    zone_key = Ecto.UUID.generate()

    assert {:ok, %{"id" => view_id} = view} =
             Domain.mutate("create_dns_view_resource", attrs, "operator", view_key)

    assert {:ok, ^view} = Domain.mutate("create_dns_view_resource", attrs, "operator", view_key)

    assert {:error, %{code: "forbidden"}} =
             Domain.mutate("create_dns_view_resource", attrs, "operator", view_key,
               caller: caller,
               scope: "ui:admin"
             )

    forward = Map.put(params("corp.example", attrs["worker_ids"]), "view_id", view_id)

    assert {:error, %{code: "forbidden"}} =
             Domain.mutate("create_forward_zone", forward, "operator", zone_key,
               caller: %{caller | scopes: ["config:read"]},
               scope: "data:write"
             )

    assert {:ok, %{"view_id" => ^view_id, "name" => "corp.example."} = zone} =
             Domain.mutate("create_forward_zone", forward, "operator", zone_key)

    assert {:ok, ^zone} = Domain.mutate("create_forward_zone", forward, "operator", zone_key)

    assert {:error, %{code: "invalid_workers"}} =
             Domain.mutate(
               "create_forward_zone",
               %{forward | "worker_ids" => ["lab"]},
               "operator",
               Ecto.UUID.generate()
             )

    assert revisions() == %{"east" => 4, "west" => 4, "lab" => 1}

    for id <- ~w(east west) do
      assert {:ok, %{"plan" => %{"services" => [%{"config" => config}]}}} =
               Domain.preview_target(id)

      assert [
               %{"id" => ^view_id, "recursion_enabled" => true, "client_rules" => ^rules},
               %{"id" => "fallback"}
             ] = config["views"]

      assert [%{"view_id" => ^view_id, "name" => "corp.example."}] = config["forward_zones"]
      assert {:error, %{code: "not_found"}} = Domain.get_target(id)
    end

    assert Enum.count(Domain.list_audit(), &(&1["operation"] == "create_dns_view_resource")) == 1
    assert Enum.count(Domain.list_audit(), &(&1["operation"] == "create_forward_zone")) == 2
  end

  test "writes standalone zones and serializes independent Worker target assignments", %{
    caller: caller
  } do
    assert {:ok, east_west} =
             ForwardZones.create(caller, params("Corp.Example", ["west", "east"]))

    assert east_west.name == "corp.example."
    assert east_west.worker_ids == ["east", "west"]
    assert east_west.revision == 1

    assert ForwardZones.target_zones("east") == [
             %{
               "name" => "corp.example.",
               "view_id" => "fallback",
               "forwarders" => [%{"address" => "127.0.0.1", "port" => 15_353}]
             }
           ]

    assert ForwardZones.target_zones("west") == ForwardZones.target_zones("east")
    assert ForwardZones.target_zones("lab") == []
    assert revisions() == %{"east" => 2, "west" => 2, "lab" => 1}

    assert {:ok, lab_zone} = ForwardZones.create(caller, params("corp.example.", ["lab"]))
    assert lab_zone.id != east_west.id
    assert revisions() == %{"east" => 2, "west" => 2, "lab" => 2}

    assert {:error, %{code: "forward_zone_conflict"}} =
             ForwardZones.update(
               caller,
               east_west.id,
               1,
               params("corp.example.", ["east", "lab"])
             )

    assert {:ok, edited} =
             ForwardZones.update(caller, east_west.id, 1, params("Private.Example", ["lab"]))

    assert edited.revision == 2
    assert ForwardZones.target_zones("east") == []

    assert Enum.map(ForwardZones.target_zones("lab"), & &1["name"]) == [
             "corp.example.",
             "private.example."
           ]

    assert revisions() == %{"east" => 3, "west" => 3, "lab" => 3}
    assert {:error, %{code: "revision_conflict"}} = ForwardZones.delete(caller, east_west.id, 1)
    assert {:ok, :deleted} = ForwardZones.delete(caller, east_west.id, edited.revision)
    assert revisions() == %{"east" => 3, "west" => 3, "lab" => 4}
    assert Enum.map(ForwardZones.target_zones("lab"), & &1["name"]) == ["corp.example."]
  end

  test "requires registered Workers, normalized upstreams, and a write scope", %{caller: caller} do
    assert {:error, %{code: "invalid_workers"}} = ForwardZones.create(caller, params(".", []))

    assert {:error, %{code: "invalid_workers"}} =
             ForwardZones.create(caller, params(".", ["west", "west"]))

    assert {:error, %{code: "worker_not_found"}} =
             ForwardZones.create(caller, params(".", ["missing"]))

    assert {:error, %{code: "invalid_domain"}} =
             ForwardZones.create(caller, params("bad..example", ["east"]))

    invalid_ip = Map.put(params(".", ["east"]), "forwarders", [%{"address" => "upstream.test"}])
    assert {:error, %{code: "invalid_address"}} = ForwardZones.create(caller, invalid_ip)

    read_only = %{caller | scopes: ["config:read"]}
    assert {:error, %{code: "forbidden"}} = ForwardZones.create(read_only, params(".", ["east"]))

    ipv6 = Map.put(params(".", ["east"]), "forwarders", [%{"address" => "2001:0DB8::4"}])
    assert {:ok, fallback} = ForwardZones.create(caller, ipv6)
    assert fallback.name == "."
    assert fallback.forwarders == [%{"address" => "2001:db8::4", "port" => 53}]
  end

  test "Worker target review is invalidated and legacy suffixes remain while assigned keys win",
       %{
         caller: caller
       } do
    prior = [
      %{
        "name" => "preserved.example.",
        "forwarders" => [%{"address" => "192.0.2.1", "port" => 53}]
      },
      %{
        "name" => "replaced.example.",
        "forwarders" => [%{"address" => "192.0.2.2", "port" => 53}]
      }
    ]

    service =
      DomainFixtures.service("east", 1)
      |> put_in(["config", "forward_zones"], prior)

    assert {:ok, _} = Domain.mutate("put_service", service, "test", Ecto.UUID.generate())
    assert {:ok, stale_preview} = Domain.preview_target("east")
    assert {:ok, _} = ForwardZones.create(caller, params("replaced.example", ["east"]))

    confirmation = %{
      "worker_id" => "east",
      "expected_revision" => stale_preview["worker_revision"]
    }

    assert {:error, %{code: "revision_conflict"}} =
             Domain.mutate("confirm_target", confirmation, "test", Ecto.UUID.generate())

    assert {:ok, review} = Domain.preview_target("east")
    [service] = review["plan"]["services"]

    assert service["config"]["forward_zones"] == [
             Map.put(hd(prior), "view_id", "fallback"),
             %{
               "name" => "replaced.example.",
               "view_id" => "fallback",
               "forwarders" => [%{"address" => "127.0.0.1", "port" => 15_353}]
             }
           ]
  end

  test "limits a forwarding zone to the Workers of its parent View", %{caller: caller} do
    attrs = %{"name" => "private", "worker_ids" => ["east", "west"]}
    assert {:ok, view} = DnsViews.save_resource(caller, attrs)
    id = view["id"]
    zone_params = Map.put(params("corp.example", ["east"]), "view_id", id)

    assert {:ok, fallback} = ForwardZones.create(caller, params("corp.example", ["east"]))
    assert {:ok, scoped} = ForwardZones.create(caller, zone_params)
    assert scoped.dns_view_id == id

    assert {:ok, %{zones: [^scoped], workers: [%{id: "east"}, %{id: "west"}]}} =
             ForwardZones.list(caller, id)

    assert {:ok, %{zones: [^fallback]}} = ForwardZones.list(caller, "fallback")

    assert ForwardZones.target_zones("east") |> Enum.map(& &1["view_id"]) |> Enum.sort() ==
             Enum.sort(["fallback", id])

    assert {:error, %{code: "invalid_workers"}} =
             ForwardZones.update(caller, scoped.id, scoped.revision, %{
               zone_params
               | "worker_ids" => ["lab"]
             })

    assert {:error, %{code: "conflict"}} =
             DnsViews.save_resource(
               caller,
               Map.merge(attrs, %{
                 "id" => id,
                 "expected_revision" => view["revision"],
                 "worker_ids" => ["west"]
               })
             )

    assert {:error, %{code: "conflict"}} = DnsViews.delete_resource(caller, id, view["revision"])
  end

  test "edits forwarding zones through the parent View's React schema forms", %{caller: caller} do
    assert {:ok, parent} =
             DnsViews.save_resource(caller, %{
               "name" => "internal",
               "worker_ids" => ["east", "west"]
             })

    {:ok, view, _html} =
      live(build_conn(), "/management/dns/views/#{parent["id"]}/zones/forwarding")

    assert has_element?(view, "h1", "Forwarding Zones")
    refute has_element?(view, "#forward-zone-editor[phx-hook]")

    view |> element("#add-forward-zone") |> render_click()
    assert has_element?(view, "[phx-hook='SchemaModal']")
    modal = view |> element("[phx-hook='SchemaModal']") |> render()
    assert modal =~ "checkbox-group"
    assert modal =~ "East Worker"
    refute modal =~ "Lab Worker"

    render_hook(view, "submit_modal", params("shared.example", ["east", "west"]))
    assert has_element?(view, "tr", "shared.example.")
    assert has_element?(view, "tr", "East Worker")
    assert has_element?(view, "tr", "West Worker")
    refute has_element?(view, "[phx-hook='SchemaModal']")

    view |> element("button[title='Edit forwarding zone']") |> render_click()
    assert render(view) =~ "Edit forwarding zone"
    render_hook(view, "submit_modal", params("private.example", ["lab"]))
    refute has_element?(view, "tr", "private.example.")
    render_hook(view, "submit_modal", params("private.example", ["east"]))

    refute has_element?(view, "tr", "shared.example.")
    assert has_element?(view, "tr", "private.example.")
    assert has_element?(view, "tr", "East Worker")

    view |> element("button[title='Delete forwarding zone']") |> render_click()
    refute has_element?(view, "tr", "private.example.")
  end

  test "checks the WorkerPlan suffix limit after combining legacy and assigned zones", %{
    caller: caller
  } do
    legacy =
      for i <- 1..64 do
        %{
          "name" => "legacy-#{i}.example.",
          "forwarders" => [%{"address" => "192.0.2.1", "port" => 53}]
        }
      end

    service =
      DomainFixtures.service("east", 1)
      |> put_in(["config", "forward_zones"], legacy)

    assert {:ok, _} = Domain.mutate("put_service", service, "test", Ecto.UUID.generate())
    assert {:ok, zone} = ForwardZones.create(caller, params("legacy-1.example", ["east"]))

    assert {:error, %{code: "too_many"}} =
             ForwardZones.create(caller, params("new.example", ["east"]))

    assert {:error, %{code: "too_many"}} =
             ForwardZones.update(caller, zone.id, 1, params("new.example", ["east"]))

    assert Enum.map(ForwardZones.target_zones("east"), & &1["name"]) == ["legacy-1.example."]
  end

  defp params(name, workers) do
    %{
      "name" => name,
      "forwarders" => [%{"address" => "127.0.0.1", "port" => 15_353}],
      "worker_ids" => workers
    }
  end

  defp revisions do
    Repo.all(Worker) |> Map.new(&{&1.id, &1.revision})
  end
end
