defmodule YellowDog.Management.FlowAlertsTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias YellowDog.Management.{
    Auth,
    DomainFixtures,
    FlowAlerts,
    FlowAudit,
    Repo,
    WorkerConnections
  }

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    {:ok, caller} = Auth.authenticate(Plug.Test.conn(:get, "/"), :http)
    {:ok, %{"worker" => %{"id" => worker_id}}} = WorkerConnections.create("West")
    payload = DomainFixtures.flow_sample_v2(%{"revision" => 3}, "audit")

    sample = %FlowAudit{
      version: 2,
      service_id: payload["service_id"],
      revision: payload["revision"],
      alerts: payload["alerts"],
      rows: payload["rows"],
      captured_at_ms: payload["captured_at_ms"]
    }

    %{worker_id: worker_id, caller: caller, sample: sample}
  end

  defp record(id, sample, days), do: FlowAlerts.record(id, sample, days, fn -> :ok end)

  test "only incident fields survive cache eviction, isolated by Worker and reader permissions",
       %{worker_id: id, caller: caller, sample: sample} do
    assert {:ok, 3} = record(id, sample, 7)
    FlowAudit.forget(id)
    assert [first, _, _] = records = FlowAlerts.recent(caller, id)

    assert first ==
             Map.merge(hd(sample.alerts), %{
               "first_seen_ms" => hd(sample.alerts)["observed_at_ms"],
               "service_id" => "audit",
               "revision" => 3
             })

    refute Jason.encode!(records) =~ "cdn.example.test"

    refute inspect(Repo.one!(from(a in FlowAlerts, where: a.worker_id == ^id, limit: 1))) =~
             "dhcp-"

    assert [] = FlowAlerts.recent(caller, Ecto.UUID.generate())
    assert [] = FlowAlerts.recent(%{caller | scopes: ["audit:read"]}, id)
    assert [] = FlowAlerts.recent(%{caller | scopes: ["config:read"]}, id)
    assert [] = FlowAlerts.recent(%{caller | expires_at: 0}, id)
  end

  test "merge within five minutes, ignore replays and older evidence, reopen after a gap",
       %{worker_id: id, caller: caller, sample: sample} do
    start = sample.captured_at_ms - 700_000
    alert = Map.put(hd(sample.alerts), "observed_at_ms", start)

    newer =
      alert
      |> Map.put("observed_at_ms", start + 300_000)
      |> put_in(["evidence", "connections"], 9)

    later = Map.put(newer, "observed_at_ms", start + 600_001)

    assert {:ok, 1} = record(id, %{sample | alerts: [alert, alert]}, 7)
    assert {:ok, 0} = record(id, %{sample | alerts: [newer]}, 7)
    assert {:ok, 0} = record(id, %{sample | alerts: [alert]}, 7)
    assert {:ok, 0} = record(id, %{sample | alerts: [newer]}, 30)
    assert {:ok, 1} = record(id, %{sample | alerts: [later]}, 7)
    assert {:ok, 0} = record(id, %{sample | alerts: [newer]}, 7)
    assert [current, prior] = FlowAlerts.recent(caller, id)
    assert current["first_seen_ms"] == later["observed_at_ms"]
    assert prior["observed_at_ms"] == newer["observed_at_ms"]
    assert prior["first_seen_ms"] == start
    assert prior["evidence"] == %{"connections" => 9}

    old =
      Repo.one!(from(a in FlowAlerts, where: a.worker_id == ^id and a.first_seen_ms == ^start))

    assert old.expires_at_ms == newer["observed_at_ms"] + 7 * 86_400_000
  end

  test "device, transport, port, destination, service and revision distinguish incidents",
       %{worker_id: id, sample: sample} do
    beacon = List.last(sample.alerts)

    batch = [
      beacon,
      put_in(beacon, ["evidence", "protocol"], "udp"),
      put_in(beacon, ["evidence", "port"], 80),
      Map.put(beacon, "peer", "192.0.2.4"),
      Map.put(beacon, "device", "192.0.2.5")
    ]

    assert {:ok, 5} = record(id, %{sample | alerts: batch}, 7)
    assert {:ok, 0} = record(id, %{sample | alerts: Enum.reverse(batch)}, 7)
    assert {:ok, 1} = record(id, %{sample | alerts: [beacon], revision: 4}, 7)
    assert {:ok, 1} = record(id, %{sample | alerts: [beacon], service_id: "other"}, 7)
  end

  test "expired incidents disappear before the idle sweep and are physically removed",
       %{worker_id: id, caller: caller, sample: sample} do
    expired = Map.put(hd(sample.alerts), "observed_at_ms", sample.captured_at_ms - 86_401_000)

    assert {:ok, 2} =
             record(id, %{sample | alerts: [expired, List.last(sample.alerts)]}, 1)

    assert [%{"kind" => "beaconing"}] = FlowAlerts.recent(caller, id)
    assert {:ok, count} = FlowAlerts.prune()
    assert count >= 1
    assert Repo.aggregate(from(a in FlowAlerts, where: a.worker_id == ^id), :count) == 1
  end

  test "capacity is per Worker and stale overflow does not produce another notification",
       %{worker_id: id, caller: caller, sample: sample} do
    {:ok, %{"worker" => %{"id" => other}}} = WorkerConnections.create("East")
    assert {:ok, 3} = record(other, sample, 1)

    alerts =
      for n <- 1..528 do
        hd(sample.alerts)
        |> Map.put("device", "desktop-#{n}")
        |> Map.put("identity", "static")
        |> Map.put("observed_at_ms", sample.captured_at_ms - 528 + n)
      end

    for batch <- Enum.chunk_every(alerts, 24) do
      assert {:ok, 24} = record(id, %{sample | alerts: batch}, 1)
    end

    assert {:ok, 0} = record(id, %{sample | alerts: [hd(alerts)]}, 1)
    assert Repo.aggregate(from(a in FlowAlerts, where: a.worker_id == ^id), :count) == 512
    latest = FlowAlerts.recent(caller, id)
    assert length(latest) == 24
    assert hd(latest)["device"] == "desktop-528"
    assert length(FlowAlerts.recent(caller, other)) == 3
  end

  test "unsupported settings and unknown Workers do not create records",
       %{worker_id: id, caller: caller, sample: sample} do
    for days <- [0, 31, -1, "7", nil] do
      assert {:error, :invalid} = record(id, sample, days)
    end

    assert {:error, :invalid} = record(id, %{sample | version: 1}, 7)
    assert {:error, :not_found} = record(Ecto.UUID.generate(), sample, 7)
    assert {:ok, 0} = record(id, %{sample | alerts: []}, 7)
    assert [] = FlowAlerts.recent(caller, id)
  end
end
