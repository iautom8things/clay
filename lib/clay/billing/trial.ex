defmodule Clay.Billing.Trial do
  @moduledoc "One card-on-file trial per tenant, email and card."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "billing_trials" do
    field :tenant_id, :binary_id
    field :ip_hash, :string
    field :device_hash, :string

    field :state, Ecto.Enum,
      values: [:pending, :verification_required, :waitlisted, :active, :refused],
      default: :pending

    field :reason, :string
    field :terms, :map
    field :stripe_session_id, :string
    field :risk_score, :integer
    field :waitlisted_at, :utc_datetime_usec
    field :starts_at, :utc_datetime_usec
    field :ends_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
