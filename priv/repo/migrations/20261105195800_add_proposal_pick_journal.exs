defmodule Clay.Repo.Migrations.AddProposalPickJournal do
  use Ecto.Migration

  def change do
    alter table(:proposal_rounds) do
      add :pick_data, :map, null: false, default: %{}
    end
  end
end
