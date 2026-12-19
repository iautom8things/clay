defmodule Clay.Repo.Migrations.AddDurableJobsAndChat do
  use Ecto.Migration

  def change do
    create table(:jobs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, :uuid, null: false
      add :kind, :text, null: false
      add :stage, :text, null: false
      add :fraction, :float
      add :status, :text, null: false
      add :message, :text
      add :dismissed, :boolean, null: false, default: false
      add :oban_id, references(:oban_jobs, type: :bigint, on_delete: :nilify_all)
      timestamps(type: :utc_datetime_usec)
    end

    create index(:jobs, [:project_id, :inserted_at])
    create constraint(:jobs, :jobs_status, check: "status IN ('running', 'done', 'error')")

    create table(:chat_logs, primary_key: false) do
      add :project_id, :uuid, primary_key: true
      add :active, :boolean, null: false, default: false
    end

    create table(:chat_events) do
      add :project_id, :uuid, null: false
      add :event_id, :text, null: false
      add :entry, :map, null: false
      add :draft, :boolean, null: false, default: false
    end

    create unique_index(:chat_events, [:project_id, :event_id])
    create index(:chat_events, [:project_id, :id])
    create unique_index(:chat_events, [:project_id], where: "draft", name: :chat_one_draft)
  end
end
