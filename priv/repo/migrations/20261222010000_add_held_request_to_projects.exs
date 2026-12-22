defmodule Clay.Repo.Migrations.AddHeldRequestToProjects do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :held_request, :map
    end
  end
end
