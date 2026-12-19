defmodule Clay.Billing.TrialMarker do
  @moduledoc """
  A keyed hash of an email or card that has had a trial. Markers outlive account
  erasure, which only clears `trial_id`, so deleting an account does not reset
  the one-trial-per-person rule.
  """
  use Ecto.Schema

  @primary_key {:key, :string, autogenerate: false}
  schema "billing_trial_markers" do
    field :trial_id, :binary_id
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
