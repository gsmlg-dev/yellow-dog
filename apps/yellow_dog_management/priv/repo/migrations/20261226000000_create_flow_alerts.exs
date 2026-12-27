defmodule YellowDog.Management.Repo.Migrations.CreateFlowAlerts do
  use Ecto.Migration

  def change do
    create table(:management_flow_alerts) do
      add :worker_id, references(:management_workers, type: :string, on_delete: :delete_all),
        null: false

      add :service_id, :string, null: false
      add :revision, :integer, null: false
      add :fingerprint, :binary, null: false
      add :kind, :string, null: false
      add :identity, :string, null: false
      add :device, :string, null: false
      add :peer, :string
      add :evidence, :map, null: false
      add :first_seen_ms, :bigint, null: false
      add :observed_at_ms, :bigint, null: false
      add :expires_at_ms, :bigint, null: false
    end

    create unique_index(:management_flow_alerts, [:worker_id, :fingerprint, :first_seen_ms],
             name: :management_flow_incident_key
           )

    create index(:management_flow_alerts, [:worker_id, :observed_at_ms])
    create index(:management_flow_alerts, [:expires_at_ms])

    create constraint(:management_flow_alerts, :management_flow_alert_times,
             check: "first_seen_ms <= observed_at_ms AND observed_at_ms < expires_at_ms"
           )
  end
end
