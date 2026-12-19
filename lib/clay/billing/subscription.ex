defmodule Clay.Billing.Subscription do
  use Ecto.Schema
  @primary_key {:id, :string, autogenerate: false}
  schema "subscriptions" do
    field :tenant_id, :binary_id
    field :checkout_id, :binary_id
    field :price_id, :string
    field :status, :string
    field :period_start, :utc_datetime_usec
    field :period_end, :utc_datetime_usec
    field :cancel_at_period_end, :boolean, default: false
    field :event_created, :integer
    field :billing_anchor, :utc_datetime_usec
    field :renewal_at, :utc_datetime_usec
    field :revision, :integer, default: 0
  end

  def changeset(subscription, attrs) do
    subscription
    |> Ecto.Changeset.change(attrs)
    |> Ecto.Changeset.optimistic_lock(:revision, &(&1 + 1))
  end
end
