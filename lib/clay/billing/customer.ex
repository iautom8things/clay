defmodule Clay.Billing.Customer do
  use Ecto.Schema
  @primary_key {:tenant_id, :binary_id, autogenerate: false}
  schema "billing_customers" do
    field :stripe_id, :string
    field :current_subscription_id, :string
  end
end
