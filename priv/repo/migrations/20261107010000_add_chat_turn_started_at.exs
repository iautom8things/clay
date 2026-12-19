defmodule Clay.Repo.Migrations.AddChatTurnStartedAt do
  use Ecto.Migration

  def change do
    alter table(:chat_logs) do
      add :turn_started_at, :utc_datetime_usec
    end
  end
end
