defmodule Clay.Repo.Migrations.CreateScreenDecisions do
  use Ecto.Migration

  def change do
    create table(:screening_policies, primary_key: false) do
      add :id, :integer, primary_key: true
      add :mode, :text, null: false, default: "shadow"

      add :fail_closed, {:array, :text},
        null: false,
        default: ["prohibited_weapons", "sexual_content_involving_minors"]

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:screening_policies, :singleton, check: "id = 1")
    create constraint(:screening_policies, :valid_mode, check: "mode IN ('shadow', 'enforce')")

    create constraint(:screening_policies, :mandatory_categories,
             check:
               "fail_closed @> ARRAY['prohibited_weapons', 'sexual_content_involving_minors']::text[]"
           )

    create table(:screen_decisions) do
      add :project_slug, :text, null: false
      add :message_id, :text
      add :text, :text, null: false
      add :mode, :text, null: false
      add :account_kind, :text, null: false
      add :categories, :map, null: false
      add :providers, :map, null: false
      add :action, :text, null: false
      add :review_required, :boolean, null: false
      add :review_label, :text
      add :reviewed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:screen_decisions, [:inserted_at],
             where: "review_required AND reviewed_at IS NULL"
           )

    create index(:screen_decisions, [:project_slug, :message_id])

    create constraint(:screen_decisions, :valid_action,
             check: "action IN ('allow', 'hold', 'block')"
           )

    create constraint(:screen_decisions, :valid_mode, check: "mode IN ('shadow', 'enforce')")

    create constraint(:screen_decisions, :valid_review_label,
             check: "review_label IN ('safe', 'unsafe', 'uncertain')"
           )
  end
end
