defmodule Clay.Repo.Migrations.CreateFitClaims do
  use Ecto.Migration

  def change do
    create table(:fit_claims, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :restrict), null: false
      # Kept when the project goes, so deleting it never frees fit credit.
      add :project_id, references(:projects, type: :binary_id, on_delete: :nilify_all)
      add :part_id, :text, null: false
      add :photo, :text, null: false
      add :photo_sha256, :text, null: false
      add :paper, :text, null: false
      # The settling revision's ledger reservations; empty when it ran unmetered.
      add :reservation_ids, {:array, :binary_id}, null: false, default: []
      add :revision, :integer
      add :credits, :decimal, precision: 20, scale: 9, null: false, default: 0
      add :settled_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:fit_claims, [:project_id, :part_id])
    # One photo opens one claim.
    create unique_index(:fit_claims, [:tenant_id, :photo_sha256])
    create index(:fit_claims, [:tenant_id, :inserted_at])
    create constraint(:fit_claims, :fit_claims_credits_check, check: "credits >= 0")
  end
end
