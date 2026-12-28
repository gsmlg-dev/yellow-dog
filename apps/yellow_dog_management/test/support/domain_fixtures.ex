defmodule YellowDog.Management.DomainFixtures do
  def zone(name \\ "example.test.") do
    ns = "ns1." <> name

    %{
      "name" => name,
      "records" => [
        %{
          "name" => name,
          "type" => "SOA",
          "ttl" => 300,
          "data" => %{
            "mname" => ns,
            "rname" => "hostmaster." <> name,
            "serial" => 1,
            "refresh" => 3600,
            "retry" => 600,
            "expire" => 86_400,
            "minimum" => 300
          }
        },
        %{"name" => name, "type" => "NS", "ttl" => 300, "data" => %{"host" => ns}},
        %{"name" => ns, "type" => "A", "ttl" => 300, "data" => %{"address" => "192.0.2.10"}}
      ]
    }
  end

  def service(worker_id, revision, state \\ "running") do
    %{
      "worker_id" => worker_id,
      "id" => "dns",
      "type" => "dns",
      "desired_state" => state,
      "config" => %{"listen_address" => "127.0.0.1", "port" => 5300},
      "expected_revision" => revision
    }
  end

  def flow_audit(id, revision) do
    %{
      "worker_id" => id,
      "instance_id" => "flow_audit",
      "type" => "flow_audit",
      "expected_revision" => revision,
      "desired_state" => "running",
      "config" => %{
        "listen_address" => "10.1.0.3",
        "port" => 2055,
        "networks" => ["10.1.0.0/24"],
        "exporter" => "10.1.0.1",
        "devices" => %{"10.1.0.2" => "office-laptop"}
      }
    }
  end

  def flow_sample(target, service_id) do
    now = System.system_time(:millisecond)

    %{
      "version" => 1,
      "revision" => target["revision"],
      "service_id" => service_id,
      "captured_at_ms" => now,
      "dropped" => 0,
      "rows" => [
        %{
          "device" => "office-laptop",
          "peer" => "192.0.2.31",
          "domains" => ["cdn.example.test"],
          "upload_bytes" => 512,
          "download_bytes" => 1998,
          "flows" => 2,
          "last_seen_ms" => now - 2000
        }
      ]
    }
  end

  def flow_sample_v2(target, service_id) do
    sample = flow_sample(target, service_id)
    [row] = sample["rows"]
    row = Map.put(row, "identity", "static")

    common = %{
      "device" => "dhcp-0123456789abcdef",
      "identity" => "lease",
      "peer" => "192.0.2.4",
      "observed_at_ms" => row["last_seen_ms"]
    }

    Map.merge(sample, %{
      "version" => 2,
      "rows" => [row],
      "lease_status" => "ready",
      "dns_status" => "ready",
      "alerts" => [
        Map.merge(common, %{"kind" => "dns_bypass", "evidence" => %{"connections" => 3}}),
        Map.merge(common, %{
          "kind" => "asymmetric_upload",
          "peer" => nil,
          "evidence" => %{"upload_bytes" => 12_000_000, "download_bytes" => 50}
        }),
        Map.merge(common, %{
          "kind" => "beaconing",
          "device" => "2001:db8::1",
          "identity" => "ip",
          "peer" => "2001:db8:1::2",
          "evidence" => %{
            "port" => 443,
            "protocol" => "tcp",
            "connections" => 8,
            "interval_ms" => 30_000,
            "jitter_ms" => 100
          }
        })
      ]
    })
  end
end
