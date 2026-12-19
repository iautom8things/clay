defmodule Clay.Repo.Migrations.AddSessionBootstrap do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      modify :source_ip, :string, null: true
      add :bootstrap_token_hash, :binary
      add :bootstrap_expires_at, :utc_datetime
      add :bootstrap_consumed_at, :utc_datetime_usec
    end

    create unique_index(:sessions, [:bootstrap_token_hash])

    execute """
    CREATE FUNCTION public.consume_bootstrap(token_hash bytea, peer_ip text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
    DECLARE session_id uuid;
    BEGIN
      IF peer_ip IS NULL OR octet_length(token_hash) <> 32 THEN RETURN NULL; END IF;
      UPDATE public.sessions
      SET source_ip = host(peer_ip::inet),
          bootstrap_consumed_at = clock_timestamp() AT TIME ZONE 'UTC'
      WHERE bootstrap_token_hash = token_hash AND bootstrap_consumed_at IS NULL
        AND bootstrap_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
        AND state = 'active' AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
      RETURNING id INTO session_id;
      IF NOT FOUND THEN RETURN NULL; END IF;
      RETURN public.session_state(session_id);
    END $$;
    """

    execute "REVOKE ALL ON FUNCTION public.consume_bootstrap(bytea, text) FROM PUBLIC"
  end

  def down do
    execute "DROP FUNCTION public.consume_bootstrap(bytea, text)"

    execute "UPDATE sessions SET source_ip = '0.0.0.0', state = 'inactive' WHERE source_ip IS NULL"

    drop index(:sessions, [:bootstrap_token_hash])

    alter table(:sessions) do
      modify :source_ip, :string, null: false
      remove :bootstrap_token_hash
      remove :bootstrap_expires_at
      remove :bootstrap_consumed_at
    end
  end
end
