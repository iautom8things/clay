defmodule Clay.Repo.Migrations.AddChatTotalsToWorkerEventCursors do
  use Ecto.Migration

  # The chat consumer's running totals (Clay.Runner.Replies), moved with its
  # cursor, so a page never re-reads the session's earlier events. Other
  # consumers leave them at 0. Nothing hosted is deployed yet, so no
  # totals need backfilling.
  def change do
    alter table(:worker_event_cursors) do
      add :text_bytes, :bigint, null: false, default: 0
      add :tool_entries, :bigint, null: false, default: 0
    end
  end
end
