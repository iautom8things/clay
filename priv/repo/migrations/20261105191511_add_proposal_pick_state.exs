defmodule Clay.Repo.Migrations.AddProposalPickState do
  use Ecto.Migration

  def change do
    alter table(:proposal_rounds) do
      add :pick_state, :string
      add :pick_error, :text
      add :before_revision, :integer
    end
  end
end
