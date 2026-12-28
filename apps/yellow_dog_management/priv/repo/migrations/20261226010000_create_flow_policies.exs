defmodule YellowDog.Management.Repo.Migrations.CreateFlowPolicies do
  use Ecto.Migration

  def change do
    create table(:management_flow_policies, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :worker_id, references(:management_workers, type: :string, on_delete: :delete_all),
        null: false

      add :revision, :integer, null: false
      add :kind, :string, null: false
      add :target, :string, null: false
      add :issued_at_ms, :bigint, null: false
      add :expires_at_ms, :bigint, null: false
      add :revoked_at_ms, :bigint
      add :status, :string, null: false
    end

    create index(:management_flow_policies, [:worker_id, :status])
    create index(:management_flow_policies, [:expires_at_ms])

    create constraint(:management_flow_policies, :flow_policy_bounds,
             check:
               "kind IN ('dns', 'alias') AND revision > 0 AND expires_at_ms - issued_at_ms IN (300000, 900000, 3600000) AND status IN ('pending','applied','failed','preexisting','removed')"
           )
  end
end
