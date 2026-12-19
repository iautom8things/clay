defmodule Clay.Repo.Migrations.CreateProposals do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :parent_id, references(:projects, type: :binary_id, on_delete: :delete_all)
    end

    create index(:projects, [:parent_id])

    create table(:proposal_rounds, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :request, :text, null: false
      add :images, {:array, :string}, default: [], null: false
      add :baseline, :map, default: %{}, null: false
      add :picked_proposal_id, :binary_id
      add :picked_at, :utc_datetime_usec
      add :cancelled_at, :utc_datetime_usec
      add :swept_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:proposal_rounds, [:project_id, :inserted_at])

    create table(:proposals, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :round_id, references(:proposal_rounds, type: :binary_id, on_delete: :delete_all),
        null: false

      add :project_id, references(:projects, type: :binary_id, on_delete: :nilify_all)
      add :backend, :string, null: false
      add :model, :string
      add :effort, :string
      add :state, :string, default: "queued", null: false
      add :metrics, :map, default: %{}, null: false
      add :failure, :text
      timestamps(type: :utc_datetime_usec)
    end

    create index(:proposals, [:round_id])
    create unique_index(:proposals, [:project_id])
    create index(:proposals, [:state])
  end
end
