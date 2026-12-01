defmodule YellowDog.Management.Repo.Migrations.ScopePendingCloudImportsToDnsViews do
  use Ecto.Migration

  def change do
    alter table(:management_cloud_dns_bindings) do
      add :dns_view_id, references(:management_dns_views, type: :uuid, on_delete: :delete_all)
      add :worker_ids, {:array, :string}, null: false, default: []
    end

    create index(:management_cloud_dns_bindings, [:dns_view_id])
  end
end
