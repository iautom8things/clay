defmodule Clay.Repo.Migrations.CreateWorkerEventConsumers do
  use Ecto.Migration

  # A worker-event consumer that is on, since `started_at`, when its cursors
  # moved to each session's latest event. Clay.Runner.Cursors.stop/1 deletes the
  # row when the consumer turns off, so the next start/1 moves them again.
  def change do
    create table(:worker_event_consumers, primary_key: false) do
      add :consumer, :text, primary_key: true
      add :started_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end
  end
end
