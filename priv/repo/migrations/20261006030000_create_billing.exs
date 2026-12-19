defmodule Clay.Repo.Migrations.CreateBilling do
  use Ecto.Migration

  def change do
    create table(:billing_customers, primary_key: false) do
      add :tenant_id, references(:tenants, type: :binary_id), primary_key: true
      add :stripe_id, :text, null: false
    end

    create unique_index(:billing_customers, [:stripe_id])

    create table(:billing_checkouts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :tenant_id, references(:billing_customers, column: :tenant_id, type: :binary_id),
        null: false

      add :offer_key, :text, null: false
      add :offer, :map, null: false
      add :stripe_id, :text
      add :state, :text, null: false, default: "pending"
      add :expires_at, :utc_datetime_usec, null: false
    end

    create unique_index(:billing_checkouts, [:stripe_id])

    create table(:billing_events, primary_key: false) do
      add :id, :text, primary_key: true
      add :type, :text, null: false
      add :created, :bigint, null: false
    end

    create table(:subscriptions, primary_key: false) do
      add :id, :text, primary_key: true

      add :tenant_id, references(:billing_customers, column: :tenant_id, type: :binary_id),
        null: false

      add :checkout_id, references(:billing_checkouts, type: :binary_id), null: false
      add :price_id, :text, null: false
      add :status, :text, null: false
      add :period_start, :utc_datetime_usec, null: false
      add :period_end, :utc_datetime_usec, null: false
      add :cancel_at_period_end, :boolean, null: false, default: false
      add :event_created, :bigint, null: false
    end

    create index(:subscriptions, [:tenant_id])

    create table(:billing_founders) do
      add :tenant_id, references(:tenants, type: :binary_id), null: false
      add :offer_key, :text, null: false
      add :checkout_id, references(:billing_checkouts, type: :binary_id)
      add :invited_at, :utc_datetime_usec, null: false
      add :starts_at, :utc_datetime_usec, null: false
      add :first_login_at, :utc_datetime_usec
      add :paid, :boolean, null: false, default: false
      add :reserved_until, :utc_datetime_usec
    end

    create unique_index(:billing_founders, [:tenant_id, :offer_key])
    create index(:billing_founders, [:offer_key])
  end
end
