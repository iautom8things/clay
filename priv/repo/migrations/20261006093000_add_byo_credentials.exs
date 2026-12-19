defmodule Clay.Repo.Migrations.AddByoCredentials do
  use Ecto.Migration

  def up do
    create table(:byo_credentials, primary_key: false) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :provider, :text, null: false
      add :ciphertext, :binary, null: false
      add :wrapped_key, :binary, null: false
      add :kms_key_id, :text, null: false
      add :connected_by, references(:users, type: :binary_id, on_delete: :nilify_all)
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:byo_credentials, :byo_credentials_provider,
             check: "provider IN ('openrouter')"
           )

    alter table(:sessions) do
      add :sealed_credential, :binary
    end

    create constraint(:sessions, :sessions_sealed_credential,
             check: "sealed_credential IS NULL OR payer <> 'clay'"
           )

    execute """
    CREATE FUNCTION public.session_credential(session uuid) RETURNS bytea
    LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
      SELECT sealed_credential FROM public.sessions
      WHERE id = session AND state = 'active' AND payer <> 'clay'
        AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
    $$;
    """

    execute "REVOKE ALL ON FUNCTION public.session_credential(uuid) FROM PUBLIC"
  end

  def down do
    execute "DROP FUNCTION public.session_credential(uuid)"
    drop constraint(:sessions, :sessions_sealed_credential)

    alter table(:sessions) do
      remove :sealed_credential
    end

    drop table(:byo_credentials)
  end
end
