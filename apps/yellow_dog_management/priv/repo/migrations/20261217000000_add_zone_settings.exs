defmodule YellowDog.Management.Repo.Migrations.AddZoneSettings do
  use Ecto.Migration

  def change do
    alter table(:management_zones) do
      add :default_ttl, :integer, null: false, default: 300
      add :cloud_sync_paused, :boolean, null: false, default: false
    end

    create constraint(:management_zones, :management_zones_default_ttl_nonnegative,
             check: "default_ttl >= 0"
           )

    create index(:management_cloud_dns_bindings, [:zone_id])
  end
end
