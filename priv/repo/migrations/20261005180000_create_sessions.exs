defmodule Clay.Repo.Migrations.CreateSessions do
  use Ecto.Migration

  def change do
    create table(:sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, :binary_id, null: false
      add :project_id, :binary_id, null: false
      add :reservation_id, :binary_id, null: false
      add :task_arn, :text, null: false
      add :attempt_token, :binary_id, null: false
      add :source_ip, :string, null: false
      add :image_digest, :string, null: false
      add :tool_profile, :string, null: false
      add :lease_expires_at, :utc_datetime, null: false
      add :state, :string, null: false, default: "active"
      timestamps(type: :utc_datetime)
    end

    create unique_index(:sessions, [:attempt_token])
    create unique_index(:sessions, [:task_arn])
    create index(:sessions, [:state, :lease_expires_at])

    create constraint(:sessions, :sessions_state_check,
             check: "state IN ('active', 'inactive', 'stopped', 'quarantined')"
           )
  end
end
