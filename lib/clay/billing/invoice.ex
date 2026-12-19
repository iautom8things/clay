defmodule Clay.Billing.Invoice do
  use Ecto.Schema
  @primary_key {:id, :string, autogenerate: false}
  schema "billing_invoices" do
    field :tenant_id, :binary_id
    field :subscription_id, :string
    field :period_start, :utc_datetime_usec
    field :period_end, :utc_datetime_usec
    field :service_start, :utc_datetime_usec
    field :service_end, :utc_datetime_usec
    field :anchor, :utc_datetime_usec
    field :founder_first, :boolean, default: false
  end
end
