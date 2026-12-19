defmodule Clay.Repo.Migrations.AddProjectStorage do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :storage_version, :bigint, null: false, default: 0
      add :checkpoint_sha256, :text
      add :storage_lease_token, :binary_id
      add :storage_lease_session_id, :binary_id
      add :storage_lease_expires_at, :utc_datetime_usec
    end

    create constraint(:projects, :storage_lease_complete,
             check:
               "(storage_lease_token IS NULL AND storage_lease_session_id IS NULL AND storage_lease_expires_at IS NULL) OR (storage_lease_token IS NOT NULL AND storage_lease_session_id IS NOT NULL AND storage_lease_expires_at IS NOT NULL)"
           )
  end
end
