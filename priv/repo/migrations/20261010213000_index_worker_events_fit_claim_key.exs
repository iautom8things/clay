defmodule Clay.Repo.Migrations.IndexWorkerEventsFitClaimKey do
  use Ecto.Migration

  # The fit-claim consumer looks for an earlier send of a claim by its photo's
  # key (Clay.FitClaims.Hosted), not by reading every earlier event of the session.
  def change do
    create index(:worker_events, [:session_id, "(payload->>'key')"],
             where: "kind = 'fit_claim'",
             name: :worker_events_fit_claim_key
           )
  end
end
