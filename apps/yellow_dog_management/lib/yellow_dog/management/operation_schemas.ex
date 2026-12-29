defmodule YellowDog.Management.OperationSchemas do
  @moduledoc false
  alias YellowDog.ConfigSpec

  def string(max \\ 256), do: %{"type" => "string", "maxLength" => max}
  def text(max \\ 256), do: Map.put(string(max), "minLength", 1)

  def integer(min \\ 0, max \\ 2_147_483_647),
    do: %{"type" => "integer", "minimum" => min, "maximum" => max}

  def boolean, do: %{"type" => "boolean"}
  def enum(values), do: %{"type" => "string", "enum" => values}
  def nullable(schema), do: %{"anyOf" => [schema, %{"type" => "null"}]}
  def array(schema, max \\ 100), do: %{"type" => "array", "items" => schema, "maxItems" => max}

  def object(props, required \\ nil),
    do: %{
      "type" => "object",
      "properties" => props,
      "required" => required || Map.keys(props),
      "additionalProperties" => false
    }

  def uuid,
    do:
      Map.put(
        text(36),
        "pattern",
        "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
      )

  def identity, do: Map.put(text(64), "pattern", "^[A-Za-z0-9][A-Za-z0-9._-]*$")
  def digest, do: Map.put(text(64), "pattern", "^[a-f0-9]{64}$")
  def revision, do: integer(1)
  def task_key, do: enum(~w(ip_city ip_country))
  def kind, do: enum(~w(city country))
  def paging, do: %{"page" => integer(1, 100_000), "page_size" => integer(1, 100)}
  def scope, do: %{"worker_id" => identity(), "service_id" => uuid()}
  def expected, do: %{"expected_revision" => revision()}

  def worker_fields,
    do: %{
      "name" => text(128),
      "profile_name" => identity(),
      "expected_capabilities" =>
        Map.put(array(enum(ConfigSpec.service_types()), 16), "uniqueItems", true)
    }

  def service_fields,
    do: %{
      "instance_id" => identity(),
      "type" => enum(ConfigSpec.service_types()),
      "desired_state" => enum(~w(running stopped)),
      "config" => service_config(dns_config(), false)
    }

  defp service_config(dns, normalized?) do
    flow =
      object(
        %{
          "listen_address" => text(45),
          "port" => integer(1, 65_535),
          "exporter" => text(45),
          "networks" => Map.put(array(text(49), 128), "minItems", 1),
          "lease_source" => enum(~w(disabled local opnsense native)),
          "history_days" => integer(0, 30),
          "response_mode" => enum(~w(disabled dns alias both)),
          "exclude_peers" => array(text(49), 128),
          "upload_threshold_bytes" => integer(1, 1_099_511_627_776),
          "upload_ratio" => integer(2, 1_000),
          "quiet_start_utc" => integer(0, 23),
          "quiet_end_utc" => integer(0, 23),
          "devices" => %{
            "type" => "object",
            "maxProperties" => 1024,
            "propertyNames" => text(45),
            "additionalProperties" => identity()
          }
        },
        ~w(listen_address port exporter networks)
      )

    Map.update!(
      dns,
      "oneOf",
      &(&1 ++ [flow, dhcp_config(:v4, normalized?), dhcp_config(:v6, normalized?)])
    )
  end

  # Keep the wire schema closed. ConfigSpec checks subnet membership, address
  # ownership, MAC/DUID uniqueness and collisions across the complete plan.
  defp dhcp_config(family, normalized?) do
    address = if family == :v4, do: ipv4(), else: Map.put(text(45), "pattern", "^[0-9A-Fa-f:.]+$")
    required = ~w(interface server_id subnet range_start range_end lease_time dns_servers)

    props = %{
      "interface" => Map.put(text(15), "pattern", "^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$"),
      "server_id" => address,
      "listen_address" => address,
      "port" => integer(1, 65_535),
      "client_port" => integer(1, 65_535),
      "subnet" => text(49),
      "range_start" => address,
      "range_end" => address,
      "lease_time" => integer(60, 31_536_000),
      "dns_servers" => Map.merge(array(address, 4), %{"minItems" => 1, "uniqueItems" => true}),
      "excluded" => Map.put(array(address, 4096), "uniqueItems", true),
      "reservations" => array(reservation(family, address), 4096)
    }

    required = if normalized?, do: Map.keys(props), else: required

    case family do
      :v4 ->
        object(Map.put(props, "router", address), required)

      :v6 ->
        object(Map.put(props, "preferred_lifetime", integer(1, 31_536_000)), [
          "preferred_lifetime" | required
        ])
    end
  end

  defp reservation(:v4, address) do
    object(%{
      "mac" => Map.put(text(17), "pattern", "^[0-9A-Fa-f][02468aAcCeE](:[0-9A-Fa-f]{2}){5}$"),
      "ip" => address
    })
  end

  defp reservation(:v6, address) do
    object(%{
      "duid" => Map.put(text(260), "pattern", "^([0-9A-Fa-f]{2}){3,130}$"),
      "iaid" => integer(0, 0xFFFFFFFF),
      "ip" => address
    })
  end

  # Service input and stored config: the policy keys are optional and default in the WorkerPlan.
  def dns_config,
    do: %{
      "oneOf" => [
        object(dns_config_props(false), ~w(listen_address port)),
        network_dns_config(false)
      ]
    }

  # Normalized WorkerPlans always carry query policy. Logging remains optional.
  def plan_dns_config,
    do: %{
      "oneOf" => [
        object(
          dns_config_props(true),
          ~w(listen_address port recursion allow_query forward_zones)
        ),
        network_dns_config(true)
      ]
    }

  defp network_dns_config(normalized?) do
    protocols = ~w(udp tcp dot doq doh)

    transports =
      Map.new(protocols, fn protocol ->
        props = %{
          "enabled" => boolean(),
          "port" => integer(1, 65_535),
          "listen" => listen_scope()
        }

        props =
          if protocol in ~w(dot doq doh),
            do: Map.put(props, "certificate_id", uuid()),
            else: props

        schema = object(props, if(normalized?, do: ~w(enabled port), else: []))
        {protocol, if(protocol == "doh", do: doh_schema(schema), else: schema)}
      end)

    props =
      dns_config_props(normalized?)
      |> Map.drop(~w(listen_address port))
      |> Map.merge(%{
        "listen" => listen_scope(),
        "transports" => object(transports, if(normalized?, do: protocols, else: []))
      })

    object(props, if(normalized?, do: Map.keys(props) -- ~w(views logging), else: ["listen"]))
  end

  defp doh_schema(schema) do
    proxy =
      object(%{"trusted_cidrs" => Map.put(array(text(49), 128), "minItems", 1)})
      |> Map.put(
        "description",
        "Terminate TLS at a trusted reverse proxy. The Worker accepts HTTP with X-Forwarded-Proto set to https and X-Forwarded-For from these proxy networks."
      )

    schema
    |> put_in(["properties", "reverse_proxy"], proxy)
    |> Map.put("not", %{"required" => ~w(certificate_id reverse_proxy)})
  end

  defp listen_scope do
    %{
      "oneOf" => [
        object(%{"mode" => enum(~w(all all_ipv4 all_ipv6))}),
        object(%{
          "mode" => enum(["specific"]),
          "addresses" =>
            array(text(45), 32) |> Map.merge(%{"minItems" => 1, "uniqueItems" => true})
        })
      ]
    }
  end

  defp dns_logging(normalized?) do
    categories = ConfigSpec.dns_logging_defaults()["categories"]
    sample_ppm = integer(0, 1_000_000)

    diagnostics =
      object(
        %{
          "starts_at" => integer(0, 253_402_300_798),
          "expires_at" => integer(1, 253_402_300_799),
          "sample_ppm" => sample_ppm,
          "details" => boolean(),
          "reveal_names" => boolean(),
          "reveal_clients" => boolean()
        },
        if(normalized?, do: nil, else: ~w(starts_at expires_at))
      )
      |> Map.put("description", "Unix seconds in UTC. Diagnostics last 1 to 3600 seconds.")

    object(
      %{
        "categories" => Map.put(array(enum(categories), length(categories)), "uniqueItems", true),
        "sample_ppm" => sample_ppm,
        "slow_ms" => integer(0, 86_400_000),
        "diagnostics" => diagnostics
      },
      if(normalized?, do: ~w(categories sample_ppm slow_ms), else: [])
    )
  end

  defp dns_config_props(normalized?) do
    forwarder_props = %{"address" => text(45), "port" => integer(1, 65_535)}
    forwarder = object(forwarder_props, if(normalized?, do: nil, else: ["address"]))
    forward_zone = %{"name" => text(253), "forwarders" => array(forwarder, 8)}

    forward_zone =
      if normalized?, do: Map.put(forward_zone, "view_id", identity()), else: forward_zone

    props = %{
      "listen_address" => ipv4(),
      "port" => integer(1, 65_535),
      "logging" => dns_logging(normalized?),
      "recursion" => boolean(),
      "allow_query" => array(text(49), 128),
      "forward_zones" => array(object(forward_zone, ~w(name forwarders)), 64),
      "views" =>
        array(
          object(
            %{
              "id" => text(64),
              "priority" => integer(0, 9_223_372_036_854_775_807),
              "recursion_enabled" => boolean(),
              "client_rules" =>
                array(
                  %{
                    "oneOf" => [
                      object(%{"action" => enum(~w(allow deny)), "kind" => enum(["any"])}),
                      object(%{
                        "action" => enum(~w(allow deny)),
                        "kind" => enum(["networks"]),
                        "networks" => array(text(49), 128)
                      })
                    ]
                  },
                  128
                )
            },
            ~w(id recursion_enabled client_rules)
          ),
          129
        )
    }

    if normalized?, do: props, else: Map.delete(props, "views")
  end

  def ipv4,
    do:
      Map.put(
        text(15),
        "pattern",
        "^(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$"
      )

  defp forwarder_address, do: %{"anyOf" => [ipv4(), ipv6(64)]}

  defp ipv6(max \\ 45) do
    hex = "[0-9A-Fa-f]{1,4}"
    groups = fn count -> Enum.join(List.duplicate(hex, count), ":") end
    ipv4_pattern = ipv4()["pattern"] |> String.trim_leading("^") |> String.trim_trailing("$")

    compressed =
      for left <- 0..7 do
        right = if left == 7, do: "", else: "(?:#{hex}(?::#{hex}){0,#{6 - left}})?"
        groups.(left) <> "::" <> right
      end

    embedded =
      for left <- 0..5 do
        groups.(left) <> "::(?:#{hex}:){0,#{5 - left}}" <> ipv4_pattern
      end

    alternatives = [groups.(8), groups.(6) <> ":" <> ipv4_pattern] ++ compressed ++ embedded

    Map.put(text(max), "pattern", "^(?:" <> Enum.join(alternatives, "|") <> ")$(?![\\s\\S])")
  end

  def record do
    soa =
      object(
        Map.merge(
          %{"mname" => text(253), "rname" => text(253), "serial" => integer(0, 4_294_967_295)},
          Map.new(~w(refresh retry expire minimum), &{&1, integer()})
        )
      )

    variants = [
      {"SOA", soa},
      {"NS", object(%{"host" => text(253)})},
      {"A", object(%{"address" => ipv4()})},
      {"AAAA", object(%{"address" => ipv6()})},
      {"CNAME", object(%{"target" => text(253)})},
      {"MX", object(%{"preference" => integer(0, 65_535), "exchange" => text(253)})},
      {"TXT", object(%{"strings" => Map.put(array(string(255), 255), "minItems", 1)})},
      {"PTR", object(%{"target" => text(253)})},
      {"SRV",
       object(%{
         "priority" => integer(0, 65_535),
         "weight" => integer(0, 65_535),
         "port" => integer(0, 65_535),
         "target" => text(253)
       })},
      {"CAA", object(%{"flags" => integer(0, 255), "tag" => text(15), "value" => string(4096)})},
      {"HTTPS",
       object(%{
         "priority" => integer(0, 65_535),
         "target" => text(253),
         "params" => string(8192)
       })},
      {"SVCB",
       object(%{
         "priority" => integer(0, 65_535),
         "target" => text(253),
         "params" => string(8192)
       })}
    ]

    %{
      "oneOf" =>
        Enum.map(variants, fn {type, data} ->
          object(%{
            "name" => text(253),
            "type" => enum([type]),
            "ttl" => integer(),
            "data" => data
          })
        end)
    }
  end

  def zone_content, do: object(%{"name" => text(253), "records" => array(record(), 1024)})

  def zone_input(extra \\ %{}, optional \\ %{}) do
    props =
      Map.merge(Map.merge(extra, optional), %{
        "name" => text(253),
        "records" => array(record(), 1024),
        "content" => zone_content()
      })

    object(props, Map.keys(extra))
    |> Map.put("oneOf", [
      %{"required" => ["name", "records"], "not" => %{"required" => ["content"]}},
      %{
        "required" => ["content"],
        "not" => %{"anyOf" => [%{"required" => ["name"]}, %{"required" => ["records"]}]}
      }
    ])
  end

  def dns_view_id, do: %{"anyOf" => [uuid(), enum(["fallback"])]}

  def rule do
    common = %{"action" => enum(~w(allow deny))}

    %{
      "oneOf" => [
        object(Map.put(common, "kind", enum(["any"]))),
        object(
          Map.merge(common, %{"kind" => enum(["networks"]), "networks" => array(text(64), 128)})
        ),
        object(
          Map.merge(common, %{
            "kind" => enum(["countries"]),
            "countries" => array(Map.put(text(2), "pattern", "^[A-Z]{2}$"), 249)
          })
        )
      ]
    }
  end

  def view_fields,
    do: %{
      "priority" => integer(0, 9_223_372_036_854_775_807),
      "enabled" => boolean(),
      "recursion_enabled" => boolean(),
      "ecs_enabled" => boolean(),
      "client_rules" => array(rule(), 128),
      "fallback_forwarders" =>
        array(object(%{"address" => forwarder_address(), "port" => integer(1, 65_535)}), 128),
      "fallback_timeout" => integer(100, 30_000),
      "fallback_retries" => integer(0, 5)
    }

  def acl_fields,
    do: %{
      "name" => Map.put(text(128), "pattern", "^[A-Za-z0-9][A-Za-z0-9._-]*$"),
      "description" => string(255),
      "rules" => array(rule(), 128)
    }

  def worker do
    object(
      Map.merge(worker_fields(), %{
        "id" => identity(),
        "revision" => revision(),
        "actual_state" => enum(["unknown"]),
        "connection_status" => enum(~w(not_yet_connected connected offline)),
        "last_seen_at" => nullable(string(40)),
        "applied_revision" => nullable(revision()),
        "applied_digest" => nullable(digest())
      })
    )
  end

  def service,
    do:
      object(
        Map.merge(service_fields(), %{
          "id" => uuid(),
          "worker_id" => identity(),
          "actual_state" => enum(["unknown"]),
          "worker_revision" => revision()
        }),
        ~w(id worker_id instance_id type desired_state config actual_state)
      )

  def zone,
    do:
      object(
        %{
          "id" => uuid(),
          "name" => text(253),
          "view_id" => dns_view_id(),
          "revision" => revision(),
          "records" => array(record(), 1024)
        },
        ~w(id name revision records)
      )

  def zone_metadata,
    do:
      object(%{
        "id" => uuid(),
        "name" => text(253),
        "view_id" => dns_view_id(),
        "revision" => revision(),
        "record_count" => integer(),
        "latest_version" => nullable(revision()),
        "service_count" => integer(),
        "worker_count" => integer()
      })

  def version(detail \\ false) do
    props = %{
      "id" => uuid(),
      "resource_id" => uuid(),
      "version" => revision(),
      "source_revision" => revision(),
      "digest" => digest()
    }

    object(if(detail, do: Map.put(props, "content", zone_content()), else: props))
  end

  def assignment_input,
    do:
      object(%{
        "worker_id" => identity(),
        "service_id" => uuid(),
        "resource_version_id" => uuid()
      })

  def revisions,
    do: %{
      "type" => "object",
      "maxProperties" => 512,
      "propertyNames" => identity(),
      "additionalProperties" => revision()
    }

  def assignments do
    row =
      object(%{
        "id" => uuid(),
        "worker_id" => identity(),
        "worker_name" => text(128),
        "service_id" => uuid(),
        "service_instance_id" => identity(),
        "zone_id" => uuid(),
        "resource_id" => uuid(),
        "resource_version_id" => uuid(),
        "version" => revision()
      })

    object(%{
      "zone_id" => uuid(),
      "assignment_token" => digest(),
      "worker_revisions" => revisions(),
      "assignments" => array(row, 256)
    })
  end

  def view do
    props =
      Map.merge(view_fields(), %{
        "id" => uuid(),
        "worker_id" => identity(),
        "service_id" => uuid(),
        "name" => text(63),
        "is_default" => boolean(),
        "revision" => revision(),
        "inserted_at" => string(40),
        "updated_at" => string(40)
      })
      |> Map.put("priority", nullable(integer(0, 9_223_372_036_854_775_807)))

    object(props)
  end

  def acl,
    do:
      object(
        Map.merge(acl_fields(), %{
          "id" => uuid(),
          "worker_id" => identity(),
          "service_id" => uuid(),
          "revision" => revision(),
          "inserted_at" => string(40),
          "updated_at" => string(40)
        })
      )

  def plan do
    resource =
      object(
        %{
          "id" => identity(),
          "type" => enum(["dns_zone"]),
          "schema_version" => %{"const" => 1},
          "version" => revision(),
          "content" => zone_content(),
          "digest" => digest(),
          "view_id" => identity()
        },
        ~w(id type schema_version version content digest)
      )

    service =
      object(%{
        "id" => identity(),
        "type" => enum(ConfigSpec.service_types()),
        "desired_state" => enum(~w(running stopped)),
        "config" => service_config(plan_dns_config(), true),
        "resources" => array(identity(), 256)
      })

    object(%{
      "schema_version" => %{"const" => 1},
      "worker_id" => identity(),
      "revision" => revision(),
      "services" => array(service, length(ConfigSpec.service_types())),
      "resources" => array(resource, 256)
    })
  end

  def target(detail \\ false) do
    props = %{
      "id" => uuid(),
      "worker_id" => identity(),
      "revision" => revision(),
      "digest" => digest(),
      "status" => enum(["prepared"]),
      "actual_state" => enum(["unknown"])
    }

    object(
      if(detail,
        do: Map.put(props, "plan", plan()),
        else: Map.put(props, "prepared_at", string(40))
      )
    )
  end

  def published_target do
    target(true)
    |> Map.update!("properties", fn properties ->
      Map.merge(properties, %{
        "worker_revision" => revision(),
        "export_scope" => export_scope()
      })
    end)
    |> Map.update!("required", &["worker_revision", "export_scope" | &1])
  end

  def export_scope,
    do:
      object(%{
        "scope" => enum(["dns_zones"]),
        "excluded" => array(enum(~w(dns_acls geoip_artifacts)), 2)
      })

  def preview do
    delta = %{
      "added" => array(identity(), 256),
      "replaced" => array(identity(), 256),
      "removed" => array(identity(), 256)
    }

    lifecycle =
      array(
        object(%{
          "id" => identity(),
          "from" => enum(~w(running stopped)),
          "to" => enum(~w(running stopped))
        }),
        64
      )

    object(%{
      "worker_id" => identity(),
      "worker_revision" => revision(),
      "next_target_revision" => revision(),
      "previous_plan" => nullable(plan()),
      "plan" => plan(),
      "diff" =>
        object(%{
          "services" => object(Map.put(delta, "lifecycle", lifecycle)),
          "resources" => object(delta)
        }),
      "status" => enum(["prepared_preview"]),
      "actual_state" => enum(["unknown"]),
      "export_scope" => export_scope()
    })
  end

  def task,
    do:
      object(%{
        "key" => task_key(),
        "label" => string(128),
        "enabled" => boolean(),
        "cron" => text(128),
        "revision" => revision()
      })

  def job do
    props = %{
      "id" => integer(1, 9_223_372_036_854_775_807),
      "task_key" => task_key(),
      "state" => enum(~w(available scheduled executing retryable completed discarded cancelled)),
      "attempt" => integer(),
      "max_attempts" => integer(1),
      "verification" => enum(["unknown"])
    }

    object(
      Map.merge(
        props,
        Map.new(
          ~w(inserted_at attempted_at completed_at discarded_at scheduled_at),
          &{&1, nullable(string(40))}
        )
      )
    )
  end

  def artifact do
    object(%{
      "digest" => digest(),
      "kind" => kind(),
      "format" => enum(["mmdb"]),
      "size" => integer(0, 9_223_372_036_854_775_807),
      "inserted_at" => string(40),
      "verification" => enum(["unknown"]),
      "available" => %{"type" => "null"}
    })
  end

  def audit,
    do:
      object(%{
        "id" => uuid(),
        "actor" => text(128),
        "operation" => text(64),
        "inserted_at" => string(40)
      })

  def page(item),
    do:
      object(%{
        "items" => array(item),
        "page" => integer(1, 100_000),
        "page_size" => integer(1, 100),
        "has_next" => boolean()
      })

  def error,
    do:
      object(
        %{
          "code" => text(128),
          "message" => text(2048),
          "details" => %{"type" => ["object", "array"]}
        },
        ~w(code message)
      )
end
