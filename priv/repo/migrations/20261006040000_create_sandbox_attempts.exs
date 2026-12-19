defmodule Clay.Repo.Migrations.CreateSandboxAttempts do
  use Ecto.Migration

  def change do
    create table(:sandbox_attempts, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id), null: false
      add :tenant_id, references(:tenants, type: :binary_id), null: false
      add :project_id, references(:projects, type: :binary_id), null: false
      add :session_id, :binary_id, null: false
      add :reservation_id, :binary_id, null: false
      add :kind, :text, null: false
      add :speculative, :boolean, null: false, default: false
      add :adapter, :text, null: false
      add :image_digest, :text, null: false
      add :request, :map, null: false
      add :bootstrap_ciphertext, :binary, null: false
      add :bootstrap_hash, :binary, null: false
      add :bootstrap_consumed_at, :utc_datetime_usec
      add :state, :text, null: false
      add :task_ids, {:array, :text}, null: false, default: []
      add :stop_requested_at, :utc_datetime_usec
      add :lease_expires_at, :utc_datetime, null: false
      add :last_activity_at, :utc_datetime_usec, null: false
      add :launched_at, :utc_datetime_usec
      add :terminal_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:sandbox_attempts, [:session_id])
    create unique_index(:sandbox_attempts, [:bootstrap_hash])

    create unique_index(:sandbox_attempts, [:user_id],
             where: "terminal_at IS NULL",
             name: :sandbox_one_inflight
           )

    create index(:sandbox_attempts, [:terminal_at, :lease_expires_at])
    create index(:sandbox_attempts, [:user_id, :inserted_at], where: "speculative")

    create constraint(:sandbox_attempts, :sandbox_attempts_state,
             check:
               "state IN ('admitted', 'launch_unknown', 'running', 'stopping', 'stopped') AND ((state = 'stopped') = (terminal_at IS NOT NULL))"
           )

    create table(:sandbox_terminals, primary_key: false) do
      add :attempt_id, references(:sandbox_attempts, type: :binary_id), primary_key: true
      add :task_ids, {:array, :text}, null: false
      add :observed_at, :utc_datetime_usec, null: false
      add :observations, :map, null: false
    end
  end
end
