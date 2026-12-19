defmodule Clay.Repo.Migrations.CreateBillingTrials do
  use Ecto.Migration

  def change do
    create table(:billing_trials, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, references(:tenants, type: :binary_id), null: false
      add :ip_hash, :text
      add :state, :text, null: false, default: "pending"
      add :reason, :text
      add :terms, :map, null: false
      add :stripe_session_id, :text
      add :risk_score, :integer
      add :waitlisted_at, :utc_datetime_usec
      add :starts_at, :utc_datetime_usec
      add :ends_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:billing_trials, [:tenant_id])
    create index(:billing_trials, [:state, :starts_at])

    create constraint(:billing_trials, :billing_trials_state,
             check:
               "state IN ('pending', 'verification_required', 'waitlisted', 'active', 'refused')"
           )

    create constraint(:billing_trials, :billing_trials_active_period,
             check: "state <> 'active' OR (starts_at IS NOT NULL AND ends_at > starts_at)"
           )

    create table(:billing_trial_markers, primary_key: false) do
      add :key, :text, primary_key: true
      add :trial_id, references(:billing_trials, type: :binary_id, on_delete: :nilify_all)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:billing_trial_markers, [:trial_id])
  end
end
