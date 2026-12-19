defmodule Clay.Repo.Migrations.AddCardToProjects do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :card, :map
      add :card_read_at, :bigint
    end
  end
end
