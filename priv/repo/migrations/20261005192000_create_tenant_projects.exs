defmodule Clay.Repo.Migrations.CreateTenantProjects do
  use Ecto.Migration

  def up do
    create table(:projects, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :restrict), null: false
      add :slug, :text, null: false
      add :dir, :text, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:projects, [:dir])
    create index(:projects, [:tenant_id])

    alter table(:tenants) do
      add :settings, :map, null: false, default: %{}
      add :settings_imported, :boolean, null: false, default: false
    end

    flush()

    if Application.get_env(:clay, :local_owner, false) and not Clay.Hosted.enabled?() do
      Clay.Projects.import_workspace!(Clay.Accounts.local_owner!())

      execute """
      UPDATE private_chat_entries AS entry SET project_slug = project.id::text
      FROM projects AS project WHERE entry.project_slug = project.slug
      """

      execute """
      UPDATE screen_decisions AS decision SET project_slug = project.id::text
      FROM projects AS project WHERE decision.project_slug = project.slug
      """
    end
  end

  def down do
    execute """
    UPDATE private_chat_entries AS entry SET project_slug = project.slug
    FROM projects AS project WHERE entry.project_slug = project.id::text
    """

    execute """
    UPDATE screen_decisions AS decision SET project_slug = project.slug
    FROM projects AS project WHERE decision.project_slug = project.id::text
    """

    drop table(:projects)

    alter table(:tenants) do
      remove :settings
      remove :settings_imported
    end
  end
end
