defmodule Clay.Billing.Founder do
  use Ecto.Schema

  schema "billing_founders" do
    field :tenant_id, :binary_id
    field :offer_key, :string
    field :checkout_id, :binary_id
    field :invited_at, :utc_datetime_usec
    field :starts_at, :utc_datetime_usec
    field :first_login_at, :utc_datetime_usec
    field :paid, :boolean, default: false
    field :reserved_until, :utc_datetime_usec
  end
end
