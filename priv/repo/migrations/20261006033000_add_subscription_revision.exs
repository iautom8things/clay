defmodule Clay.Repo.Migrations.AddSubscriptionRevision do
  use Ecto.Migration

  def change do
    alter table(:subscriptions) do
      add :revision, :bigint, null: false, default: 0
    end
  end
end
