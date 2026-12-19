defmodule Clay.Repo.Migrations.AddSessionIdsToUserTokens do
  use Ecto.Migration

  def up do
    alter table(:users_tokens) do
      add :session_id, :uuid
    end

    execute "UPDATE users_tokens SET session_id = id WHERE context = 'session'"
    create index(:users_tokens, [:session_id])

    create constraint(:users_tokens, :session_tokens_require_session_id,
             check: "context != 'session' OR session_id IS NOT NULL"
           )
  end

  def down do
    drop constraint(:users_tokens, :session_tokens_require_session_id)
    drop index(:users_tokens, [:session_id])

    alter table(:users_tokens) do
      remove :session_id
    end
  end
end
