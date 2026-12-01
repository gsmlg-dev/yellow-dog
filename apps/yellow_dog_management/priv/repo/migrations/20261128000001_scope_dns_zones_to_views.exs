defmodule YellowDog.Management.Repo.Migrations.ScopeDnsZonesToViews do
  use Ecto.Migration

  def up do
    # A null parent denotes the built-in fallback, including all existing zones.
    alter table(:management_zones) do
      add :dns_view_id,
          references(:management_dns_views, type: :binary_id, on_delete: :nilify_all)
    end

    alter table(:management_dns_forward_zones) do
      add :dns_view_id, references(:management_dns_views, type: :binary_id, on_delete: :restrict)
    end

    drop unique_index(:management_zones, [:name])

    create unique_index(:management_zones, [:name],
             where: "deleted_at IS NULL AND dns_view_id IS NULL"
           )

    create unique_index(:management_zones, [:dns_view_id, :name],
             where: "deleted_at IS NULL AND dns_view_id IS NOT NULL"
           )

    create index(:management_zones, [:dns_view_id])
    create index(:management_dns_forward_zones, [:dns_view_id])
  end

  def down do
    drop index(:management_dns_forward_zones, [:dns_view_id])
    drop index(:management_zones, [:dns_view_id])
    drop unique_index(:management_zones, [:dns_view_id, :name])
    drop unique_index(:management_zones, [:name])
    create unique_index(:management_zones, [:name], where: "deleted_at IS NULL")

    alter table(:management_dns_forward_zones) do
      remove :dns_view_id
    end

    alter table(:management_zones) do
      remove :dns_view_id
    end
  end
end
