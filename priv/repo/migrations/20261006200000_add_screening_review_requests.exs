defmodule Clay.Repo.Migrations.AddScreeningReviewRequests do
  use Ecto.Migration

  def change do
    alter table(:screen_decisions) do
      add :review_requested_at, :utc_datetime_usec
      add :released_at, :utc_datetime_usec
    end

    create constraint(:screen_decisions, :release_needs_a_stopped_request,
             check: "released_at IS NULL OR action IN ('hold', 'block')"
           )
  end
end
