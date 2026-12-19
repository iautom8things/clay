defmodule Clay.Repo.Migrations.AddRetentionAndDeletion do
  use Ecto.Migration

  def change do
    alter table(:tenants) do
      add :deletion_requested_at, :utc_datetime_usec
      add :purge_after, :utc_datetime_usec
    end

    for table <- [:chat_events, :private_chat_entries, :screen_decisions] do
      alter table(table) do
        add :legal_hold, :boolean, null: false, default: false
        add :hold_reason, :text
      end
    end
  end
end
