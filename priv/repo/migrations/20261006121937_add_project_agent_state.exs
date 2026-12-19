defmodule Clay.Repo.Migrations.AddProjectAgentState do
  use Ecto.Migration

  # Null until a project that predates these columns adopts its project.json values.
  def change do
    alter table(:projects) do
      add :agent_backend, :text
      add :agent_sessions, :map
    end
  end
end
