defmodule Clay.Repo.Migrations.CreateCheckpoints do
  use Ecto.Migration

  def change do
    create table(:checkpoints) do
      add :project_id, references(:projects, type: :binary_id, on_delete: :restrict), null: false
      add :version, :bigint, null: false
      add :sha256, :text, null: false
      add :size, :bigint, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:checkpoints, [:project_id, :version])
    create index(:checkpoints, [:project_id, :sha256])
    create constraint(:checkpoints, :checkpoint_size_positive, check: "size > 0")
  end
end
