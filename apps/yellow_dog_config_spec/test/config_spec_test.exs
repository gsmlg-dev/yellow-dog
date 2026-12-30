defmodule YellowDog.ConfigSpecTest do
  use ExUnit.Case, async: true

  alias YellowDog.ConfigSpec

  defp zone(id, name, address) do
    %{
      "id" => id,
      "type" => "dns_zone",
      "schema_version" => 1,
      "version" => 1,
      "content" => %{
        "name" => name,
        "records" => [
          %{
            "name" => name,
            "type" => "SOA",
            "ttl" => 3600,
            "data" => %{
              "mname" => "ns1.#{name}",
              "rname" => "hostmaster.#{name}",
              "serial" => 2_026_093_001,
              "refresh" => 3600,
              "retry" => 600,
              "expire" => 86_400,
              "minimum" => 300
            }
          },
          %{"name" => name, "type" => "NS", "ttl" => 3600, "data" => %{"host" => "ns1.#{name}"}},
          %{
            "name" => "ns1.#{name}",
            "type" => "A",
            "ttl" => 300,
            "data" => %{"address" => address}
          }
        ]
      }
    }
  end

  defp plan do
    %{
      "schema_version" => 1,
      "worker_id" => "edge-01",
      "revision" => 1,
      "services" => [
        %{
          "id" => "dns-primary",
          "type" => "dns",
          "desired_state" => "running",
          "config" => %{"listen_address" => "127.0.0.1", "port" => 1053},
          "resources" => ["zone-example"]
        }
      ],
      "resources" => [zone("zone-example", "Example.COM", "192.0.2.53")]
    }
  end

  defp error_code({:error, [%{code: code} | _]}), do: code

  defp fixture(name), do: File.read!(Path.join([__DIR__, "fixtures", name]))

  test "fixed hand-authored TOML fixtures" do
    assert {:ok, complete} = ConfigSpec.decode(fixture("complete_zone.toml"))
    assert complete["resources"] |> hd() |> get_in(["content", "records"]) |> length() == 3
    assert {:ok, multiple} = ConfigSpec.decode(fixture("multiple_zones.toml"))
    assert Enum.map(multiple["resources"], & &1["id"]) == ["zone-example", "zone-other"]
    assert hd(multiple["services"])["desired_state"] == "stopped"
    assert {:ok, empty} = ConfigSpec.decode(fixture("empty_resources.toml"))
    assert {:ok, ^empty} = ConfigSpec.decode(fixture("equivalent_empty.toml"))
    assert empty["resources"] == []
    assert hd(empty["services"])["desired_state"] == "stopped"
    assert error_code(ConfigSpec.decode(fixture("missing_reference.toml"))) == :missing_reference
    assert error_code(ConfigSpec.decode(fixture("duplicate_instances.toml"))) == :duplicate
    assert error_code(ConfigSpec.decode(fixture("duplicate_resources.toml"))) == :duplicate
    assert error_code(ConfigSpec.decode(fixture("incorrect_digest.toml"))) == :digest_mismatch

    assert error_code(ConfigSpec.decode(fixture("unsupported_service.toml"))) ==
             :unsupported_value

    assert error_code(ConfigSpec.decode(fixture("malformed.toml"))) == :invalid_toml
    assert {:ok, generated} = ConfigSpec.encode(complete)
    assert {:ok, ^complete} = ConfigSpec.decode(generated)
  end

  test "complete SOA/NS/A zone normalizes and survives a TOML round trip" do
    {:ok, normalized} = ConfigSpec.normalize_plan(plan())
    {:ok, toml} = ConfigSpec.encode(plan())
    assert {:ok, ^normalized} = ConfigSpec.decode(toml)
    assert normalized["resources"] |> hd() |> get_in(["content", "name"]) == "example.com."
    assert normalized["resources"] |> hd() |> Map.fetch!("digest") =~ ~r/\A[0-9a-f]{64}\z/
    assert {:ok, digest} = ConfigSpec.plan_digest(plan())
    assert {:ok, ^digest} = ConfigSpec.plan_digest(%{plan() | "revision" => 2})
  end

  test "resource digest ignores record order, map key order and domain case" do
    original = zone("zone-example", "Example.COM", "192.0.2.53")
    {:ok, first} = ConfigSpec.normalize_resource(original)

    reversed =
      put_in(original, ["content", "records"], Enum.reverse(original["content"]["records"]))

    {:ok, second} = ConfigSpec.normalize_resource(reversed)
    assert first == second

    rekeyed = %{
      "content" => %{"records" => reversed["content"]["records"], "name" => "example.com."},
      "version" => 1,
      "schema_version" => 1,
      "type" => "dns_zone",
      "id" => "zone-example"
    }

    assert {:ok, ^first} = ConfigSpec.normalize_resource(rekeyed)
  end

  test "SOA rname preserves mailbox local-part case" do
    resource = zone("zone-example", "Example.COM", "192.0.2.53")

    resource =
      put_in(
        resource,
        ["content", "records", Access.at(0), "data", "rname"],
        "HostMaster.Example.COM"
      )

    assert {:ok, normalized} = ConfigSpec.normalize_resource(resource)
    soa = Enum.find(normalized["content"]["records"], &(&1["type"] == "SOA"))
    assert soa["data"]["rname"] == "HostMaster.example.com."
  end

  test "declared digest is recomputed and checked" do
    {:ok, resource} = ConfigSpec.normalize_resource(zone("z", "example.com", "192.0.2.53"))
    assert {:ok, ^resource} = ConfigSpec.normalize_resource(resource)

    assert error_code(
             ConfigSpec.normalize_resource(%{resource | "digest" => String.duplicate("0", 64)})
           ) ==
             :digest_mismatch

    assert error_code(ConfigSpec.normalize_resource(%{resource | "digest" => nil})) ==
             :invalid_type
  end

  test "explicitly empty resource sets are valid and missing arrays are not" do
    empty = put_in(plan(), ["services", Access.at(0), "resources"], [])
    empty = %{empty | "resources" => []}
    assert {:ok, _} = ConfigSpec.normalize_plan(empty)
    assert error_code(ConfigSpec.normalize_plan(Map.delete(empty, "resources"))) == :missing_field
    assert error_code(ConfigSpec.normalize_plan(Map.delete(empty, "services"))) == :missing_field

    assert error_code(
             ConfigSpec.normalize_plan(
               put_in(plan(), ["services", Access.at(0), "resources"], [])
             )
           ) ==
             :unreferenced_resource
  end

  test "multiple zones and independent assignments have structured removals and lifecycle" do
    second = zone("zone-other", "other.example", "192.0.2.54")
    old = %{plan() | "resources" => plan()["resources"] ++ [second]}
    old = put_in(old, ["services", Access.at(0), "resources"], ["zone-example", "zone-other"])
    new = put_in(old, ["services", Access.at(0), "resources"], ["zone-other"])
    new = put_in(new, ["services", Access.at(0), "desired_state"], "stopped")
    new = %{new | "resources" => [second], "revision" => 2}

    assert {:ok, diff} = ConfigSpec.diff(old, new)
    assert diff["resources"]["removed"] == ["zone-example"]
    assert diff["resources"]["added"] == []
    assert diff["services"]["replaced"] == ["dns-primary"]

    assert diff["services"]["lifecycle"] ==
             [%{"id" => "dns-primary", "from" => "running", "to" => "stopped"}]

    assert {:ok, normalized} = ConfigSpec.normalize_plan(new)
    assert Enum.map(normalized["resources"], & &1["id"]) == ["zone-other"]
  end

  test "duplicate instances, resources, and references fail" do
    base = plan()

    assert error_code(
             ConfigSpec.normalize_plan(%{
               base
               | "services" => base["services"] ++ base["services"]
             })
           ) ==
             :duplicate

    assert error_code(
             ConfigSpec.normalize_plan(%{
               base
               | "resources" => base["resources"] ++ base["resources"]
             })
           ) ==
             :duplicate

    twice =
      put_in(base, ["services", Access.at(0), "resources"], ["zone-example", "zone-example"])

    assert error_code(ConfigSpec.normalize_plan(twice)) == :duplicate
  end

  test "missing references and unsupported service/record data fail explicitly" do
    base = plan()
    missing = put_in(base, ["services", Access.at(0), "resources"], ["zone-unknown"])
    assert error_code(ConfigSpec.normalize_plan(missing)) == :missing_reference
    unsupported = put_in(base, ["services", Access.at(0), "type"], "unsupported")
    assert error_code(ConfigSpec.normalize_plan(unsupported)) == :unsupported_value

    unsupported_record =
      put_in(
        base,
        ["resources", Access.at(0), "content", "records", Access.at(2), "type"],
        "HINFO"
      )

    assert error_code(ConfigSpec.normalize_plan(unsupported_record)) == :unsupported_value

    extra =
      put_in(
        base,
        ["resources", Access.at(0), "content", "records", Access.at(2), "data", "extra"],
        "x"
      )

    assert error_code(ConfigSpec.normalize_plan(extra)) == :unsupported_field
  end

  test "SRV, CAA, HTTPS and SVCB normalize and round-trip in immutable resources" do
    fixtures = [
      {"_dns._udp.example.com.", "SRV",
       %{"priority" => 10, "weight" => 20, "port" => 53, "target" => "NS1.EXAMPLE.COM"}},
      {"example.com.", "CAA", %{"flags" => 0, "tag" => "Issue", "value" => "letsencrypt.org"}},
      {"example.com.", "HTTPS",
       %{"priority" => 1, "target" => ".", "params" => ~s(port=443 alpn="h3,h2")}},
      {"_svc.example.com.", "SVCB",
       %{"priority" => 0, "target" => "SVC.EXAMPLE.NET", "params" => ""}}
    ]

    records =
      for {name, type, data} <- fixtures,
          do: %{"name" => name, "type" => type, "ttl" => 300, "data" => data}

    candidate =
      update_in(plan(), ["resources", Access.at(0), "content", "records"], &(&1 ++ records))

    assert {:ok, normalized} = ConfigSpec.normalize_plan(candidate)
    assert {:ok, toml} = ConfigSpec.encode(normalized)
    assert {:ok, ^normalized} = ConfigSpec.decode(toml)

    by_type =
      normalized["resources"]
      |> hd()
      |> get_in(["content", "records"])
      |> Map.new(&{&1["type"], &1["data"]})

    assert by_type["SRV"]["target"] == "ns1.example.com."
    assert by_type["CAA"]["tag"] == "issue"
    assert by_type["HTTPS"]["params"] == ~s(alpn="h3,h2" port=443)
    assert by_type["SVCB"]["target"] == "svc.example.net."

    for {type, data} <- [
          {"SRV", %{"priority" => 1, "weight" => 65536, "port" => 53, "target" => "."}},
          {"CAA", %{"flags" => 256, "tag" => "issue", "value" => ""}},
          {"CAA", %{"flags" => 0, "tag" => "bad-tag", "value" => ""}},
          {"HTTPS", %{"priority" => 0, "target" => "alias.example.com", "params" => "alpn=h2"}},
          {"SVCB", %{"priority" => 1, "target" => ".", "params" => "mandatory=alpn"}}
        ] do
      invalid =
        update_in(plan(), ["resources", Access.at(0), "content", "records"], fn required ->
          required ++
            [%{"name" => "svc.example.com.", "type" => type, "ttl" => 300, "data" => data}]
        end)

      assert {:error, _} = ConfigSpec.normalize_plan(invalid)
    end
  end

  test "zones without A records round-trip AAAA, CNAME, MX, TXT and PTR" do
    fixtures = [
      {"*.example.com.", "AAAA", %{"address" => "2001:0DB8:0:0:0:0:0:42"}},
      {"_Check.example.com.", "CNAME", %{"target" => "_validation.external.TEST"}},
      {"example.com.", "MX", %{"preference" => 0, "exchange" => "."}},
      {"_policy.example.com.", "TXT", %{"strings" => ["", "quoted \"text\"", "多行\n内容", <<127>>]}},
      {"reverse.example.com.", "PTR", %{"target" => "PTR.EXAMPLE.COM"}}
    ]

    records =
      Enum.map(fixtures, fn {name, type, data} ->
        %{"name" => name, "type" => type, "ttl" => 600, "data" => data}
      end)

    candidate =
      update_in(plan(), ["resources", Access.at(0), "content", "records"], fn required ->
        Enum.take(required, 2) ++ records
      end)

    assert {:ok, normalized} = ConfigSpec.normalize_plan(candidate)
    assert {:ok, toml} = ConfigSpec.encode(normalized)
    assert {:ok, ^normalized} = ConfigSpec.decode(toml)

    normalized_records = get_in(normalized, ["resources", Access.at(0), "content", "records"])
    by_type = Map.new(normalized_records, &{&1["type"], &1})
    assert by_type["AAAA"]["data"]["address"] == "2001:db8::42"
    assert by_type["CNAME"]["name"] == "_check.example.com."
    assert by_type["CNAME"]["data"]["target"] == "_validation.external.test."
    assert by_type["TXT"]["data"] == Enum.at(records, 3)["data"]

    invalid =
      update_in(candidate, ["resources", Access.at(0), "content", "records"], fn records ->
        [%{by_type["AAAA"] | "name" => by_type["CNAME"]["name"]} | records]
      end)

    assert error_code(ConfigSpec.normalize_plan(invalid)) == :invalid_zone

    for {index, field, value, error} <- [
          {2, "address", "192.0.2.1", :invalid_address},
          {4, "preference", 65_536, :invalid_integer},
          {5, "strings", [], :invalid_record},
          {5, "strings", [String.duplicate("é", 128)], :invalid_record}
        ] do
      path = ["resources", Access.at(0), "content", "records", Access.at(index), "data", field]
      assert error_code(ConfigSpec.normalize_plan(put_in(candidate, path, value))) == error
    end
  end

  test "incomplete zones and bad bounds fail" do
    no_soa = update_in(plan(), ["resources", Access.at(0), "content", "records"], &tl/1)
    assert error_code(ConfigSpec.normalize_plan(no_soa)) == :invalid_zone

    assert error_code(
             ConfigSpec.normalize_plan(%{plan() | "worker_id" => String.duplicate("a", 65)})
           ) ==
             :invalid_identity

    assert error_code(ConfigSpec.normalize_plan(%{plan() | "revision" => 0})) == :invalid_integer

    assert error_code(
             ConfigSpec.normalize_plan(%{
               plan()
               | "services" => List.duplicate(hd(plan()["services"]), 65)
             })
           ) ==
             :too_many

    assert error_code(ConfigSpec.decode(String.duplicate("#", 1_048_577))) == :too_large
  end

  test "a normalized plan cannot confirm more data than its TOML export limit" do
    long_labels = Enum.join(List.duplicate(String.duplicate("a", 60), 3), ".")

    resources =
      Enum.map(1..5, fn i ->
        base = zone("zone-#{i}", "z#{i}.example", "192.0.2.53")

        extra =
          Enum.map(1..1021, fn j ->
            %{
              "name" => "h#{j}.#{long_labels}.z#{i}.example.",
              "type" => "A",
              "ttl" => 300,
              "data" => %{"address" => "192.0.2.53"}
            }
          end)

        update_in(base, ["content", "records"], &(&1 ++ extra))
      end)

    oversized = %{plan() | "resources" => resources}

    oversized =
      put_in(oversized, ["services", Access.at(0), "resources"], Enum.map(resources, & &1["id"]))

    assert error_code(ConfigSpec.normalize_plan(oversized)) == :too_large
  end

  test "one RRset cannot have conflicting TTLs" do
    base = plan()
    a = base["resources"] |> hd() |> get_in(["content", "records"]) |> List.last()
    other_a = %{a | "ttl" => 400, "data" => %{"address" => "192.0.2.54"}}
    mixed = update_in(base, ["resources", Access.at(0), "content", "records"], &(&1 ++ [other_a]))
    assert error_code(ConfigSpec.normalize_plan(mixed)) == :inconsistent_ttl
  end

  test "one service cannot select two resource IDs for one zone name" do
    base = plan()
    other_id = zone("zone-alias", "example.com", "192.0.2.54")
    duplicated_zone = %{base | "resources" => base["resources"] ++ [other_id]}

    duplicated_zone =
      put_in(duplicated_zone, ["services", Access.at(0), "resources"], [
        "zone-example",
        "zone-alias"
      ])

    assert error_code(ConfigSpec.normalize_plan(duplicated_zone)) == :duplicate_zone
  end

  test "scope separates same-name zones and is preserved in TOML and the plan digest" do
    base = plan()
    [service] = base["services"]
    [zone] = base["resources"]

    forward = %{"name" => ".", "forwarders" => [%{"address" => "192.0.2.1"}]}

    views = [
      %{
        "id" => "internal",
        "priority" => 10,
        "recursion_enabled" => false,
        "client_rules" => [%{"action" => "allow", "kind" => "any"}]
      },
      %{"id" => "fallback", "recursion_enabled" => false, "client_rules" => []}
    ]

    config =
      Map.merge(service["config"], %{
        "views" => views,
        "forward_zones" => [
          Map.put(forward, "view_id", "internal"),
          Map.put(forward, "view_id", "fallback")
        ]
      })

    internal = Map.put(zone, "view_id", "internal")
    fallback = zone |> Map.put("view_id", "fallback") |> Map.put("id", "zone-fallback")
    service = %{service | "config" => config, "resources" => ["zone-example", "zone-fallback"]}
    scoped = %{base | "services" => [service], "resources" => [internal, fallback]}

    assert {:ok, normalized} = ConfigSpec.normalize_plan(scoped)
    assert {:ok, toml} = ConfigSpec.encode(scoped)
    assert {:ok, ^normalized} = ConfigSpec.decode(toml)

    assert Enum.map(normalized["resources"], & &1["view_id"]) == ["internal", "fallback"]

    assert Enum.map(hd(normalized["services"])["config"]["forward_zones"], & &1["view_id"]) ==
             ["fallback", "internal"]

    assert {:ok, %{"digest" => digest}} = ConfigSpec.normalize_resource(zone)
    assert {:ok, %{"digest" => ^digest}} = ConfigSpec.normalize_resource(internal)

    assert {:ok, digest} = ConfigSpec.plan_digest(scoped)

    swapped = %{
      scoped
      | "resources" => [
          %{internal | "view_id" => "fallback"},
          %{fallback | "view_id" => "internal"}
        ]
    }

    assert {:ok, other_digest} = ConfigSpec.plan_digest(swapped)
    refute other_digest == digest

    for invalid <- [Map.delete(internal, "view_id"), %{internal | "view_id" => "fallback"}] do
      assert error_code(ConfigSpec.normalize_plan(%{scoped | "resources" => [invalid, fallback]})) ==
               :duplicate_zone
    end

    for invalid <- [
          put_in(scoped, ["resources", Access.at(0), "view_id"], "missing"),
          put_in(
            scoped,
            ["services", Access.at(0), "config", "forward_zones", Access.at(0), "view_id"],
            "missing"
          )
        ] do
      assert error_code(ConfigSpec.normalize_plan(invalid)) == :missing_reference
    end

    for invalid <- [forward, Map.put(forward, "view_id", "internal")] do
      invalid_zones = [invalid, Map.put(forward, "view_id", "internal")]

      assert error_code(
               ConfigSpec.normalize_plan(
                 put_in(
                   scoped,
                   ["services", Access.at(0), "config", "forward_zones"],
                   invalid_zones
                 )
               )
             ) == :duplicate_forward_zone
    end
  end

  test "the legacy listener format cannot create a second DNS service" do
    base = plan()
    [first] = base["services"]
    second = %{first | "id" => "dns-secondary", "resources" => []}
    second = put_in(second, ["config", "listen_address"], "0.0.0.0")

    for state <- ~w(running stopped) do
      assert error_code(
               ConfigSpec.normalize_plan(%{
                 base
                 | "services" => [first, %{second | "desired_state" => state}]
               })
             ) ==
               :duplicate_service_type
    end
  end

  test "DNS listeners inherit addresses and have independent protocol settings" do
    config = %{
      "listen" => %{"mode" => "all_ipv4"},
      "transports" => %{
        "tcp" => %{"enabled" => false},
        "doh" => %{
          "enabled" => true,
          "listen" => %{"mode" => "specific", "addresses" => ["2001:0db8::1", "192.0.2.1"]},
          "certificate_id" => "internal"
        }
      }
    }

    target = put_in(plan(), ["services", Access.at(0), "config"], config)
    assert {:ok, normalized} = ConfigSpec.normalize_plan(target)
    [service] = normalized["services"]
    assert service["config"]["listen"] == %{"mode" => "all_ipv4"}
    assert service["config"]["transports"]["udp"] == %{"enabled" => true, "port" => 53}
    assert service["config"]["transports"]["tcp"] == %{"enabled" => false, "port" => 53}
    assert service["config"]["transports"]["doq"] == %{"enabled" => false, "port" => 853}

    assert service["config"]["transports"]["doh"] == %{
             "enabled" => true,
             "port" => 443,
             "listen" => %{"mode" => "specific", "addresses" => ["192.0.2.1", "2001:db8::1"]},
             "certificate_id" => "internal"
           }

    assert {:ok, toml} = ConfigSpec.encode(target)
    assert {:ok, ^normalized} = ConfigSpec.decode(toml)

    missing_cert =
      update_in(
        target,
        ["services", Access.at(0), "config", "transports", "doh"],
        &Map.delete(&1, "certificate_id")
      )

    assert error_code(ConfigSpec.normalize_plan(missing_cert)) == :missing_field
  end

  test "only DoH can delegate TLS to explicitly trusted reverse proxies" do
    proxy = %{"trusted_cidrs" => ["::1/128", "192.0.2.3/24", "192.0.2.0/24"]}
    doh = %{"enabled" => true, "port" => 8053, "reverse_proxy" => proxy}
    config = %{"listen" => %{"mode" => "all_ipv4"}, "transports" => %{"doh" => doh}}
    target = put_in(plan(), ["services", Access.at(0), "config"], config)
    path = ["services", Access.at(0), "config", "transports", "doh"]

    assert {:ok, normalized} = ConfigSpec.normalize_plan(target)

    assert get_in(normalized, path) == %{
             "enabled" => true,
             "port" => 8053,
             "reverse_proxy" => %{"trusted_cidrs" => ["192.0.2.0/24", "::1/128"]}
           }

    assert {:ok, toml} = ConfigSpec.encode(target)
    assert {:ok, ^normalized} = ConfigSpec.decode(toml)

    for invalid <- [
          false,
          %{},
          %{"trusted_cidrs" => []},
          %{"trusted_cidrs" => ["bad"]},
          %{"trusted_cidrs" => ["192.0.2.1/0"]},
          %{"trusted_cidrs" => ["::/0"]},
          Map.put(proxy, "unknown", true)
        ] do
      assert {:error, _} =
               ConfigSpec.normalize_plan(put_in(target, path ++ ["reverse_proxy"], invalid))
    end

    assert {:error, _} =
             ConfigSpec.normalize_plan(put_in(target, path ++ ["certificate_id"], "internal"))

    for protocol <- ~w(udp tcp dot doq) do
      assert {:error, _} =
               ConfigSpec.normalize_plan(
                 put_in(target, ["services", Access.at(0), "config", "transports", protocol], doh)
               )
    end
  end

  test "Worker DNS configuration has one service and explicit wildcard modes" do
    target =
      put_in(plan(), ["services", Access.at(0), "config"], %{"listen" => %{"mode" => "all"}})

    assert {:ok, normalized} = ConfigSpec.normalize_plan(target)
    [service] = normalized["services"]
    assert service["config"]["transports"]["tcp"] == %{"enabled" => true, "port" => 53}

    for mode <- ["all_ipv4", "all_ipv6"] do
      assert {:ok, _} =
               ConfigSpec.normalize_plan(
                 put_in(target, ["services", Access.at(0), "config", "listen", "mode"], mode)
               )
    end

    second = %{service | "id" => "dns-secondary", "resources" => []}

    assert error_code(ConfigSpec.normalize_plan(%{target | "services" => [service, second]})) ==
             :duplicate_service_type

    for address <- ["0.0.0.0", "::", "192.0.2.1/24"] do
      invalid =
        put_in(target, ["services", Access.at(0), "config", "listen"], %{
          "mode" => "specific",
          "addresses" => [address]
        })

      assert error_code(ConfigSpec.normalize_plan(invalid)) == :invalid_address
    end
  end

  test "malformed TOML and semantically equivalent formatting" do
    assert error_code(ConfigSpec.decode("broken = [")) == :invalid_toml
    {:ok, encoded} = ConfigSpec.encode(plan())
    {:ok, first} = ConfigSpec.decode(encoded)

    reformatted =
      "# operator note\n\n" <> String.replace(encoded, "revision = 1", "revision=1 # same plan")

    assert {:ok, ^first} = ConfigSpec.decode(reformatted)
  end

  describe "flow audit" do
    defp audit(extra \\ %{}) do
      config = %{
        "listen_address" => "0.0.0.0",
        "port" => 2055,
        "exporter" => "192.0.2.1",
        "networks" => ["2001:0DB8::1/64", "192.0.2.7/24", "192.0.2.0/24"]
      }

      %{
        "type" => "flow_audit",
        "id" => "audit",
        "desired_state" => "running",
        "config" => Map.merge(config, extra),
        "resources" => []
      }
    end

    defp with_audit(service) do
      update_in(plan(), ["services"], &[service | &1])
    end

    test "one service per type, with no DNS zone references from flow audit" do
      assert {:ok, plan} = ConfigSpec.normalize_plan(with_audit(audit()))
      assert [audit, dns] = plan["services"]
      assert audit["config"]["devices"] == %{}
      assert audit["config"]["networks"] == ["192.0.2.0/24", "2001:db8::/64"]
      assert dns["type"] == "dns"
      assert {:ok, text} = ConfigSpec.encode(plan)
      assert {:ok, ^plan} = ConfigSpec.decode(text)

      assert {:ok, _} =
               ConfigSpec.normalize_plan(%{plan | "services" => [audit], "resources" => []})

      assert {:error, [%{code: :invalid_value, path: ["services", 0, "resources"]}]} =
               ConfigSpec.normalize_plan(with_audit(%{audit | "resources" => dns["resources"]}))

      other = %{audit | "id" => "audit-2", "desired_state" => "stopped"}

      assert {:error, [%{code: :duplicate_service_type}]} =
               ConfigSpec.normalize_plan(%{plan | "services" => [audit, dns, other]})

      assert {:error, [%{code: :duplicate}]} =
               ConfigSpec.normalize_plan(with_audit(%{audit | "id" => dns["id"]}))
    end

    test "literal IP keys survive TOML, equivalent addresses and order produce a stable digest" do
      devices = %{"192.0.2.42" => "phone-1", "2001:0DB8::A" => "phone-1"}

      raw =
        with_audit(
          audit(%{"devices" => devices, "listen_address" => "::", "exporter" => "2001:0DB8::1"})
        )

      assert {:ok, normalized} = ConfigSpec.normalize_plan(raw)
      config = hd(normalized["services"])["config"]
      assert config["devices"] == %{"192.0.2.42" => "phone-1", "2001:db8::a" => "phone-1"}
      assert config["exporter"] == "2001:db8::1"
      assert {:ok, text} = ConfigSpec.encode(raw)
      assert text =~ ~s("192.0.2.42" = "phone-1")
      assert text =~ ~s("2001:db8::a" = "phone-1")
      assert {:ok, ^normalized} = ConfigSpec.decode(text)
      assert {:ok, digest} = ConfigSpec.plan_digest(raw)

      assert {:ok, ^digest} =
               ConfigSpec.plan_digest(%{
                 normalized
                 | "services" => Enum.reverse(normalized["services"])
               })

      changed =
        put_in(raw, ["services", Access.at(0), "config", "devices", "192.0.2.42"], "phone-2")

      assert {:ok, changed_digest} = ConfigSpec.plan_digest(changed)
      refute changed_digest == digest
      assert {:ok, %{"services" => %{"replaced" => ["audit"]}}} = ConfigSpec.diff(raw, changed)
    end

    test "optional detection settings normalize without changing existing targets" do
      assert {:ok, baseline} = ConfigSpec.normalize_plan(with_audit(audit()))

      assert {:ok, ^baseline} =
               ConfigSpec.normalize_plan(with_audit(audit(ConfigSpec.flow_audit_defaults())))

      policy = %{
        "lease_source" => "local",
        "upload_threshold_bytes" => 1_099_511_627_776,
        "upload_ratio" => 15,
        "quiet_start_utc" => 23,
        "quiet_end_utc" => 4,
        "exclude_peers" => ["2001:DB8:1::9/48", "203.0.113.99/24", "203.0.113.2/24"]
      }

      assert {:ok, normalized} = ConfigSpec.normalize_plan(with_audit(audit(policy)))
      config = hd(normalized["services"])["config"]
      assert config["exclude_peers"] == ["2001:db8:1::/48", "203.0.113.0/24"]
      assert {:ok, toml} = ConfigSpec.encode(normalized)
      assert {:ok, ^normalized} = ConfigSpec.decode(toml)

      assert {:ok, %{"services" => %{"replaced" => ["audit"]}}} =
               ConfigSpec.diff(baseline, normalized)
    end

    test "only the OPNsense selector and retention limit travel in the service configuration" do
      assert {:ok, baseline} = ConfigSpec.normalize_plan(with_audit(audit()))

      assert {:ok, ^baseline} =
               ConfigSpec.normalize_plan(with_audit(audit(%{"history_days" => 0})))

      for days <- [1, 30] do
        config = %{"lease_source" => "opnsense", "history_days" => days}
        assert {:ok, text} = ConfigSpec.encode(with_audit(audit(config)))
        assert {:ok, plan} = ConfigSpec.decode(text)
        assert Map.take(hd(plan["services"])["config"], Map.keys(config)) == config
      end

      for key <- ~w(url key secret ca_file families api_key webhook_url) do
        conf = %{"lease_source" => "opnsense", key => "must-not-leave-worker"}
        assert {:error, _} = ConfigSpec.normalize_plan(with_audit(audit(conf)))
      end
    end

    test "response mode is opt-in and targets never carry individual block instructions" do
      assert {:ok, original} = ConfigSpec.normalize_plan(with_audit(audit()))

      assert {:ok, ^original} =
               ConfigSpec.normalize_plan(with_audit(audit(%{"response_mode" => "disabled"})))

      for mode <- ~w(dns alias both) do
        assert {:ok, text} = ConfigSpec.encode(with_audit(audit(%{"response_mode" => mode})))
        assert {:ok, plan} = ConfigSpec.decode(text)
        assert hd(plan["services"])["config"]["response_mode"] == mode
      end

      for extra <- [
            %{"response_mode" => true},
            %{"response_mode" => "auto"},
            %{"policies" => []},
            %{"alias" => "block"}
          ] do
        assert {:error, _} = ConfigSpec.normalize_plan(with_audit(audit(extra)))
      end
    end

    test "rejects unsafe source paths, invalid hours, thresholds, ratios and exemptions" do
      for {k, values} <- [
            {"lease_source", ["/etc/hosts", "http://example.com", nil, true]},
            {"history_days", [nil, false, "7", 2.0, -1, 31]},
            {"quiet_start_utc", [-1, 24, 2.0]},
            {"quiet_end_utc", [-1, 24, "08"]},
            {"upload_ratio", [0, 1, 1001, 2.0]},
            {"upload_threshold_bytes", [-1, 0, 1_099_511_627_777, "10485760"]},
            {"exclude_peers",
             ["*", ["example.com"], ["10.0.0.1/42"], List.duplicate("10.0.0.0/8", 129)]}
          ],
          value <- values do
        assert {:error, [%{path: ["services", 0, "config", ^k | _]}]} =
                 ConfigSpec.normalize_plan(with_audit(audit(%{k => value})))
      end
    end

    test "strictly checks collector, exporter, networks and device identity before publication" do
      too_many = Map.new(1..1025, &{"2001:db8::#{&1}", "device-#{&1}"})

      for {key, invalid} <- [
            {"listen_address", ["239.0.0.1", "127.1", "localhost", "fe80::1%eth0"]},
            {"exporter", ["0.0.0.0", "127.1", "224.0.0.1", "::1", "255.255.255.255", "host"]},
            {"port", [0, 65536, "2055"]},
            {"networks",
             [[], ["10.0.0.1"], ["::/129"], ["10.0.0.1/33"], List.duplicate("10.0.0.0/24", 129)]},
            {"devices",
             [
               [],
               too_many,
               %{"2001:db8::1" => "a", "2001:0DB8::1" => "b"},
               %{"192.0.3.1" => "other"},
               %{"2001:db8:0:1::1" => "other"},
               %{"192.0.2.3" => "bad\nlabel"},
               %{"192.0.2.3" => String.duplicate("a", 65)},
               %{"192.0.2.3" => 2},
               %{"bad.key" => "phone"}
             ]},
            {"recursion", [false]}
          ],
          value <- invalid do
        assert {:error, [%{path: ["services", 0, "config", ^key | _]}]} =
                 ConfigSpec.normalize_plan(with_audit(audit(%{key => value})))
      end

      for ip <- ["::", "ff02::1", "::ffff:192.0.2.1"] do
        service = audit(%{"listen_address" => "::", "exporter" => ip})

        assert {:error, [%{code: :invalid_address}]} =
                 ConfigSpec.normalize_plan(with_audit(service))
      end

      for key <- ~w(listen_address port exporter networks) do
        partial = update_in(audit(), ["config"], &Map.delete(&1, key))

        assert {:error, [%{code: :missing_field, path: ["services", 0, "config", ^key]}]} =
                 ConfigSpec.normalize_plan(with_audit(partial))
      end
    end
  end

  describe "dns policy config" do
    defp with_dns(extra) do
      base = plan()
      update_in(base, ["services", Access.at(0), "config"], &Map.merge(&1, extra))
    end

    defp dns_of({:ok, plan}), do: hd(plan["services"])["config"]

    test "defaults when new keys are omitted" do
      config = dns_of(ConfigSpec.normalize_plan(plan()))

      assert config == %{
               "listen_address" => "127.0.0.1",
               "port" => 1053,
               "recursion" => false,
               "allow_query" => [],
               "forward_zones" => []
             }
    end

    test "logging is optional and leaves the pre-logging plan digest unchanged" do
      assert {:ok, legacy} = ConfigSpec.decode(fixture("empty_resources.toml"))
      refute Map.has_key?(hd(legacy["services"])["config"], "logging")

      assert ConfigSpec.plan_digest(legacy) ==
               {:ok, "c61b47c512013b7e25585c33ca08b01fd673208699055ebda5060b9fabc2c519"}

      assert dns_of(ConfigSpec.normalize_plan(with_dns(%{"logging" => %{}})))["logging"] ==
               %{
                 "categories" => ~w(general query response forward recursive),
                 "sample_ppm" => 10_000,
                 "slow_ms" => 500
               }
    end

    test "logging is canonical in TOML and managed plans with either listener shape" do
      logging = %{
        "categories" => ~w(recursive query forward),
        "sample_ppm" => 0,
        "diagnostics" => %{"starts_at" => 0, "expires_at" => 3600, "reveal_names" => true}
      }

      expected = %{
        "categories" => ~w(query forward recursive),
        "sample_ppm" => 0,
        "slow_ms" => 500,
        "diagnostics" => %{
          "starts_at" => 0,
          "expires_at" => 3600,
          "sample_ppm" => 1_000_000,
          "details" => false,
          "reveal_names" => true,
          "reveal_clients" => false
        }
      }

      for listener <- [
            %{"listen_address" => "127.0.0.1", "port" => 1053},
            %{"listen" => %{"mode" => "all"}}
          ] do
        path = ["services", Access.at(0), "config"]
        target = put_in(plan(), path, Map.put(listener, "logging", logging))
        assert {:ok, normalized} = ConfigSpec.normalize_plan(target)
        assert get_in(normalized, path ++ ["logging"]) == expected
        assert {:ok, toml} = ConfigSpec.encode(target)
        assert {:ok, ^normalized} = ConfigSpec.decode(toml)
        assert {:ok, digest} = ConfigSpec.plan_digest(target)
        assert {:ok, ^digest} = ConfigSpec.plan_digest(normalized)

        for policy <- [
              %{expected | "categories" => []},
              %{expected | "sample_ppm" => 1_000_000},
              %{expected | "slow_ms" => 86_400_000},
              put_in(expected, ["diagnostics", "expires_at"], 1),
              put_in(expected, ["diagnostics", "reveal_names"], false),
              Map.delete(expected, "diagnostics")
            ] do
          assert {:ok, changed} =
                   ConfigSpec.plan_digest(put_in(target, path ++ ["logging"], policy))

          refute digest == changed
        end
      end
    end

    test "local TOML logging tables match the equivalent service map" do
      base = fixture("recursive_forward.toml")
      assert {:ok, plan} = ConfigSpec.decode(base)

      toml =
        base <>
          """

          [services.config.logging]
          categories = ["response", "query"]
          sample_ppm = 25_000

          [services.config.logging.diagnostics]
          starts_at = 1700000000
          expires_at = 1700000300
          reveal_clients = true
          """

      logging = %{
        "categories" => ~w(query response),
        "sample_ppm" => 25_000,
        "diagnostics" => %{
          "starts_at" => 1_700_000_000,
          "expires_at" => 1_700_000_300,
          "reveal_clients" => true
        }
      }

      managed = put_in(plan, ["services", Access.at(0), "config", "logging"], logging)
      assert {:ok, normalized} = ConfigSpec.normalize_plan(managed)
      assert {:ok, ^normalized} = ConfigSpec.decode(toml)
      assert ConfigSpec.plan_digest(managed) == ConfigSpec.plan_digest(normalized)
    end

    test "logging rejects unknown categories, unbounded disclosure and local sink options" do
      for {logging, suffix, code} <- [
            {false, [], :invalid_type},
            {%{"categories" => "query"}, ["categories"], :invalid_type},
            {%{"categories" => ~w(query query)}, ["categories"], :duplicate},
            {%{"categories" => ~w(query respond)}, ["categories", 1], :unsupported_value},
            {%{"sample_ppm" => 0.5}, ["sample_ppm"], :invalid_integer},
            {%{"sample_ppm" => -1}, ["sample_ppm"], :invalid_integer},
            {%{"sample_ppm" => 1_000_001}, ["sample_ppm"], :invalid_integer},
            {%{"slow_ms" => -1}, ["slow_ms"], :invalid_integer},
            {%{"slow_ms" => 86_400_001}, ["slow_ms"], :invalid_integer},
            {%{"reveal_names" => true}, ["reveal_names"], :unsupported_field},
            {%{"file" => "dns.log"}, ["file"], :unsupported_field},
            {%{"diagnostics" => nil}, ["diagnostics"], :invalid_type}
          ] do
        path = ["services", 0, "config", "logging"] ++ suffix

        assert {:error, [%{path: ^path, code: ^code}]} =
                 ConfigSpec.normalize_plan(with_dns(%{"logging" => logging}))
      end
    end

    test "diagnostics require a bounded absolute window and explicit boolean flags" do
      window = %{"starts_at" => 100, "expires_at" => 101}

      for {diagnostics, key, code} <- [
            {Map.delete(window, "starts_at"), "starts_at", :missing_field},
            {Map.delete(window, "expires_at"), "expires_at", :missing_field},
            {%{window | "starts_at" => -1}, "starts_at", :invalid_integer},
            {%{window | "expires_at" => 100}, "expires_at", :invalid_integer},
            {%{window | "expires_at" => 3701}, "expires_at", :invalid_integer},
            {%{"starts_at" => 253_402_300_798, "expires_at" => 253_402_300_800}, "expires_at",
             :invalid_integer},
            {Map.put(window, "sample_ppm", 1_000_001), "sample_ppm", :invalid_integer},
            {Map.put(window, "reveal_clients", "yes"), "reveal_clients", :invalid_type},
            {Map.put(window, "reveal_names", 1), "reveal_names", :invalid_type},
            {Map.put(window, "details", nil), "details", :invalid_type},
            {Map.put(window, "extra", true), "extra", :unsupported_field}
          ] do
        path = ["services", 0, "config", "logging", "diagnostics", key]
        plan = with_dns(%{"logging" => %{"diagnostics" => diagnostics}})
        assert {:error, [%{path: ^path, code: ^code}]} = ConfigSpec.normalize_plan(plan)
      end
    end

    test "allow_query is masked, sorted and deduplicated" do
      config =
        dns_of(
          ConfigSpec.normalize_plan(
            with_dns(%{"allow_query" => ["10.10.10.7/24", "::1/128", "10.10.10.0/24"]})
          )
        )

      assert config["allow_query"] == ["10.10.10.0/24", "::1/128"]
    end

    test "IPv4-mapped CIDRs are stored as IPv4 CIDRs" do
      config =
        dns_of(
          ConfigSpec.normalize_plan(
            with_dns(%{"allow_query" => ["::ffff:10.0.0.1/128", "::FFFF:192.168.7.9/120"]})
          )
        )

      assert config["allow_query"] == ["10.0.0.1/32", "192.168.7.0/24"]
    end

    test "allow_query rejects bad CIDRs and over-limit lists" do
      for bad <- [
            "10.0.0.0",
            "10.0.0.0/33",
            "::/129",
            "x/8",
            "10.0.0.0/-1",
            5,
            "::ffff:10.0.0.1/95",
            "::ffff:10.0.0.1/129"
          ] do
        assert error_code(ConfigSpec.normalize_plan(with_dns(%{"allow_query" => [bad]}))) in [
                 :invalid_cidr
               ]
      end

      many = for i <- 0..128, do: "10.0.#{div(i, 256)}.#{rem(i, 256)}/32"

      assert error_code(ConfigSpec.normalize_plan(with_dns(%{"allow_query" => many}))) ==
               :too_many
    end

    test "forward zones are normalized and sorted" do
      zones = [
        %{"name" => "Corp.Example", "forwarders" => [%{"address" => "10.0.0.2", "port" => 53}]},
        %{
          "name" => ".",
          "forwarders" => [%{"address" => "2001:DB8::53"}, %{"address" => "9.9.9.9"}]
        }
      ]

      config = dns_of(ConfigSpec.normalize_plan(with_dns(%{"forward_zones" => zones})))

      assert config["forward_zones"] == [
               %{
                 "name" => ".",
                 "forwarders" => [
                   %{"address" => "2001:db8::53", "port" => 53},
                   %{"address" => "9.9.9.9", "port" => 53}
                 ]
               },
               %{
                 "name" => "corp.example.",
                 "forwarders" => [%{"address" => "10.0.0.2", "port" => 53}]
               }
             ]
    end

    test "forward zone validation" do
      fwd = [%{"address" => "10.0.0.2"}]
      check = fn zones -> ConfigSpec.normalize_plan(with_dns(%{"forward_zones" => zones})) end

      assert error_code(
               check.([
                 %{"name" => "a.example", "forwarders" => fwd},
                 %{"name" => "A.example.", "forwarders" => fwd}
               ])
             ) == :duplicate_forward_zone

      assert error_code(check.([%{"name" => "a.example", "forwarders" => []}])) == :invalid_value

      assert error_code(
               check.([
                 %{
                   "name" => "a.example",
                   "forwarders" => List.duplicate(%{"address" => "10.0.0.2"}, 9)
                 }
               ])
             ) == :too_many

      for port <- [0, 65_536, "53"] do
        assert error_code(
                 check.([
                   %{
                     "name" => "a.example",
                     "forwarders" => [%{"address" => "10.0.0.2", "port" => port}]
                   }
                 ])
               ) == :invalid_integer
      end

      assert error_code(
               check.([%{"name" => "a.example", "forwarders" => [%{"address" => "nope"}]}])
             ) == :invalid_address

      assert error_code(check.([%{"name" => "a.example", "forwarders" => fwd, "x" => 1}])) ==
               :unsupported_field

      too_many =
        for i <- 1..65, do: %{"name" => "z#{i}.example", "forwarders" => fwd}

      assert error_code(check.(too_many)) == :too_many
    end

    test "unknown keys still fail" do
      assert error_code(ConfigSpec.normalize_plan(with_dns(%{"cache" => true}))) ==
               :unsupported_field

      assert error_code(ConfigSpec.normalize_plan(with_dns(%{"recursion" => "yes"}))) ==
               :invalid_type
    end

    test "recursion participates in plan_digest" do
      assert {:ok, a} = ConfigSpec.plan_digest(with_dns(%{"recursion" => false}))
      assert {:ok, b} = ConfigSpec.plan_digest(with_dns(%{"recursion" => true}))
      refute a == b
    end

    test "views preserve rule ordering and have stable priority and ID ordering in TOML" do
      rules = [
        %{"action" => "deny", "kind" => "networks", "networks" => ["192.0.2.13/24", "::1/128"]},
        %{"action" => "allow", "kind" => "any"}
      ]

      default = %{"id" => "default", "recursion_enabled" => false, "client_rules" => rules}
      top = Map.merge(default, %{"id" => "top", "priority" => 0, "recursion_enabled" => true})
      high = Map.merge(default, %{"id" => "z", "priority" => 9_223_372_036_854_775_807})
      tied = %{high | "id" => "a"}

      raw = with_dns(%{"views" => [default, high, tied, top]})
      assert {:ok, normalized} = ConfigSpec.normalize_plan(raw)
      assert {:ok, toml} = ConfigSpec.encode(normalized)
      assert {:ok, ^normalized} = ConfigSpec.decode(toml)

      views = hd(normalized["services"])["config"]["views"]
      assert Enum.map(views, & &1["id"]) == ~w(top a z default)
      assert List.last(views)["priority"] == nil
      assert List.first(views)["recursion_enabled"]

      assert [
               %{"action" => "deny", "networks" => ["192.0.2.0/24", "::1/128"]},
               %{"action" => "allow", "kind" => "any"}
             ] = hd(views)["client_rules"]

      assert {:ok, digest} = ConfigSpec.plan_digest(raw)

      assert {:ok, ^digest} =
               ConfigSpec.plan_digest(with_dns(%{"views" => [top, tied, high, default]}))

      bad_rule =
        put_in(top, ["client_rules"], [
          %{"action" => "allow", "kind" => "countries", "countries" => ["US"]}
        ])

      assert {:error, [%{code: :unsupported_value, path: path}]} =
               ConfigSpec.normalize_plan(with_dns(%{"views" => [bad_rule]}))

      assert path == ["services", 0, "config", "views", 0, "client_rules", 0, "kind"]

      assert {:ok, legacy} = ConfigSpec.normalize_plan(with_dns(%{}))
      refute Map.has_key?(hd(legacy["services"])["config"], "views")
      assert {:ok, empty} = ConfigSpec.normalize_plan(with_dns(%{"views" => []}))
      assert hd(empty["services"])["config"]["views"] == []
    end

    test "recursive_forward.toml round-trips" do
      assert {:ok, plan} = ConfigSpec.decode(fixture("recursive_forward.toml"))
      config = hd(plan["services"])["config"]
      assert config["recursion"] == true
      assert config["allow_query"] == ["10.10.10.0/24", "::1/128"]
      assert [%{"name" => "."}, %{"name" => "corp.example."}] = config["forward_zones"]
      assert {:ok, encoded} = ConfigSpec.encode(plan)
      assert {:ok, ^plan} = ConfigSpec.decode(encoded)
    end
  end
end
