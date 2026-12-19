defmodule Clay.Repo.Migrations.AddFitPhotoKinds do
  use Ecto.Migration

  # A staged fit photo goes to the worker as fit_photo and comes back as
  # fit_claim or fit_claim_refused (Clay.FitClaims.PhotoJob).
  @commands ~w(restore turn stage checkpoint stop)
  @events ~w(progress chat artifact fit_claim checkpoint turn_completed stopped command_ack)

  def up do
    kinds(:worker_commands, @commands ++ ["fit_photo"])
    kinds(:worker_events, @events ++ ["fit_claim_refused"])

    # The photo job finds its command, and its answer, by the photo's key.
    create index(:worker_commands, ["(payload->>'key')"],
             where: "kind = 'fit_photo'",
             name: :worker_commands_fit_photo_key
           )

    create index(:worker_events, [:session_id, "(payload->>'key')"],
             where: "kind = 'fit_claim_refused'",
             name: :worker_events_fit_claim_refused_key
           )
  end

  def down do
    drop index(:worker_events, [], name: :worker_events_fit_claim_refused_key)
    drop index(:worker_commands, [], name: :worker_commands_fit_photo_key)
    execute "DELETE FROM worker_commands WHERE kind = 'fit_photo'"
    execute "DELETE FROM worker_events WHERE kind = 'fit_claim_refused'"
    kinds(:worker_commands, @commands)
    kinds(:worker_events, @events)
  end

  defp kinds(table, kinds) do
    drop constraint(table, :"#{table}_kind")

    create constraint(table, :"#{table}_kind",
             check: "kind IN (#{Enum.map_join(kinds, ", ", &"'#{&1}'")})"
           )
  end
end
