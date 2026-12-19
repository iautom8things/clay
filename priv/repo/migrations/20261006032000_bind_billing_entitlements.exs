defmodule Clay.Repo.Migrations.BindBillingEntitlements do
  use Ecto.Migration

  def change do
    alter table(:subscriptions) do
      add :billing_anchor, :utc_datetime_usec
      add :renewal_at, :utc_datetime_usec
    end

    alter table(:billing_customers) do
      add :current_subscription_id,
          references(:subscriptions, type: :text, on_delete: :nilify_all)
    end

    create table(:billing_invoices, primary_key: false) do
      add :id, :text, primary_key: true

      add :tenant_id, references(:billing_customers, column: :tenant_id, type: :binary_id),
        null: false

      add :subscription_id, references(:subscriptions, type: :text), null: false
      add :period_start, :utc_datetime_usec, null: false
      add :period_end, :utc_datetime_usec, null: false
      add :service_start, :utc_datetime_usec, null: false
      add :service_end, :utc_datetime_usec, null: false
      add :anchor, :utc_datetime_usec, null: false
      add :founder_first, :boolean, null: false, default: false
    end

    create index(:billing_invoices, [:subscription_id])
  end
end
