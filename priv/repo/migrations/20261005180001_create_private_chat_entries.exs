defmodule Clay.Repo.Migrations.CreatePrivateChatEntries do
  use Ecto.Migration

  def change do
    create table(:private_chat_entries, primary_key: false) do
      add :id, :text, primary_key: true
      add :project_slug, :text, null: false
      add :entry, :map, null: false
    end

    create index(:private_chat_entries, [:project_slug, :id])
  end
end
