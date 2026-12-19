defmodule Clay.Repo.Migrations.IndexSessionsLeaseExpiresAt do
  use Ecto.Migration

  # The fit-claim consumer's sweep reads only sessions whose lease ran in the
  # last day (Clay.FitClaims.Hosted.pending/1), not every session ever made.
  def change do
    create index(:sessions, [:lease_expires_at])
  end
end
