defmodule Clay.Billing.Checkout do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "billing_checkouts" do
    field :tenant_id, :binary_id
    field :offer_key, :string
    field :offer, :map
    field :stripe_id, :string
    field :state, :string, default: "pending"
    field :expires_at, :utc_datetime_usec
  end
end
