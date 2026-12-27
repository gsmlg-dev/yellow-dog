defmodule YellowDog.ConfigSpec.FlowPolicyTest do
  use ExUnit.Case, async: true

  alias YellowDog.ConfigSpec.FlowPolicy

  @now 1_800_000_000_000
  @audit %{
    "type" => "flow_audit",
    "desired_state" => "running",
    "config" => %{
      "response_mode" => "both",
      "networks" => ["192.0.2.0/24", "2001:db8:1::/48"],
      "exporter" => "198.51.100.1",
      "listen_address" => "198.51.100.2"
    }
  }
  @dns %{"type" => "dns", "desired_state" => "running"}
  @plan %{"worker_id" => "edge", "revision" => 3, "services" => [@audit, @dns]}

  test "only exact normalized names and canonical external addresses are eligible" do
    assert FlowPolicy.permitted?(@plan, "dns", "a-1.example.test")
    assert FlowPolicy.permitted?(@plan, "alias", "203.0.113.1")
    assert FlowPolicy.permitted?(@plan, "alias", "2001:db8::1")

    for name <-
          ~w(*.example.com EXAMPLE.com host.local srv.internal a..b 1.2.3.4 a.test. localhost x.arpa) do
      refute FlowPolicy.permitted?(@plan, "dns", name)
    end

    for ip <- ~w(10.0.0.1 172.16.0.1 192.168.0.1 100.64.0.1 169.254.0.1 127.0.0.1 224.0.0.1
                 ::1 fd00::1 fe80::1 ::ffff:192.0.2.1 2001:DB8::1 203.0.113.0/24
                 192.0.2.10 2001:db8:1::2 198.51.100.1 198.51.100.2) do
      refute FlowPolicy.permitted?(@plan, "alias", ip)
    end
  end

  test "service state and enabled actions constrain positive rules but allow cleanup" do
    for {mode, dns?, alias?} <- [
          {"disabled", false, false},
          {"dns", true, false},
          {"alias", false, true}
        ] do
      audit = put_in(@audit, ["config", "response_mode"], mode)
      plan = %{@plan | "services" => [audit, @dns]}
      assert FlowPolicy.permitted?(plan, "dns", "a.test") == dns?
      assert FlowPolicy.permitted?(plan, "alias", "203.0.113.1") == alias?
      assert FlowPolicy.valid_batch?(plan, batch([]), @now)
    end

    stopped_dns = %{@dns | "desired_state" => "stopped"}
    stopped_audit = %{@audit | "desired_state" => "stopped"}
    refute FlowPolicy.permitted?(%{@plan | "services" => [@audit, stopped_dns]}, "dns", "a.test")

    refute FlowPolicy.permitted?(
             %{@plan | "services" => [stopped_audit, @dns]},
             "alias",
             "203.0.113.1"
           )
  end

  test "a batch must match the applied plan, have bounded skew and contain only unique scoped rules" do
    a = rule(1)
    b = rule(2)
    valid = batch([a, b])
    assert FlowPolicy.valid_batch?(@plan, valid, @now + 60_000)
    assert FlowPolicy.valid_batch?(@plan, valid, @now - 5_000)
    refute FlowPolicy.valid_batch?(@plan, valid, @now + 60_001)
    refute FlowPolicy.valid_batch?(@plan, valid, @now - 5_001)

    for invalid <- [
          nil,
          Map.put(valid, "extra", true),
          %{"revision" => 3},
          %{valid | "worker_id" => "other"},
          %{valid | "revision" => 4},
          %{valid | "nonce" => "bad"},
          batch([a, %{b | "id" => a["id"]}]),
          batch([a, %{b | "target" => a["target"]}]),
          batch([a, %{b | "id" => nil}]),
          batch([a, %{b | "kind" => "unknown"}]),
          batch([a, Map.put(b, "extra", true)]),
          batch([a, %{b | "expires_at_ms" => @now}]),
          batch([a, %{b | "expires_at_ms" => @now + 3_600_001}])
        ] do
      refute FlowPolicy.valid_batch?(@plan, invalid, @now)
    end

    rules = Enum.map(1..FlowPolicy.limit(), &rule/1)
    assert FlowPolicy.valid_batch?(@plan, batch(rules), @now)
    refute FlowPolicy.valid_batch?(@plan, batch([rule(0) | rules]), @now)
  end

  defp batch(rules) do
    %{
      "worker_id" => "edge",
      "revision" => 3,
      "nonce" => "12345678-1234-4000-8000-000000000000",
      "issued_at_ms" => @now,
      "rules" => rules
    }
  end

  defp rule(n) do
    %{
      "id" => "12345678-1234-4000-8000-#{String.pad_leading(to_string(n), 12, "0")}",
      "kind" => "dns",
      "target" => "name-#{n}.test",
      "expires_at_ms" => @now + 3_600_000
    }
  end
end
