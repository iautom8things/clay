defmodule Clay.Repo.Migrations.AddProjectAgentSettings do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :agent_settings, :map, default: %{}, null: false
    end
  end
end
