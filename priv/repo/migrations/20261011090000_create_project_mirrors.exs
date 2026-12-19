defmodule Clay.Repo.Migrations.CreateProjectMirrors do
  use Ecto.Migration

  # What each hosted project's mirror on control charges against the mirror
  # budget, and when it was last opened or mirrored (Clay.Storage.Mirror). Nothing
  # hosted is deployed yet, so no mirror needs measuring.
  def change do
    create table(:project_mirrors, primary_key: false) do
      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :bytes, :bigint, null: false
      add :opened_at, :utc_datetime_usec, null: false
    end

    create index(:project_mirrors, [:opened_at])
  end
end
