defmodule Clay.Repo.Migrations.HostedFitClaims do
  use Ecto.Migration

  @kinds ~w(progress chat artifact checkpoint turn_completed stopped command_ack)

  def up do
    kinds(@kinds ++ ["fit_claim"])

    create table(:worker_event_cursors, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :consumer, :text, null: false, primary_key: true
      add :seq, :bigint, null: false, default: 0
    end

    alter table(:fit_claims) do
      add :checked_turn_at, :utc_datetime_usec
      add :tree, :map
    end
  end

  def down do
    alter table(:fit_claims) do
      remove :checked_turn_at
      remove :tree
    end

    drop table(:worker_event_cursors)
    execute "DELETE FROM worker_events WHERE kind = 'fit_claim'"
    kinds(@kinds)
  end

  defp kinds(kinds) do
    drop constraint(:worker_events, :worker_events_kind)

    create constraint(:worker_events, :worker_events_kind,
             check: "kind IN (#{Enum.map_join(kinds, ", ", &"'#{&1}'")})"
           )
  end
end
