defmodule Clay.FitClaims.Claim do
  @moduledoc "One fit-or-it's-free claim: a part that didn't fit, with its photo on the mat."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "fit_claims" do
    field :tenant_id, :binary_id
    field :project_id, :binary_id
    field :part_id, :string
    field :photo, :string
    field :photo_sha256, :string
    field :paper, :string
    field :reservation_ids, {:array, :binary_id}, default: []
    field :revision, :integer
    field :credits, :decimal, default: Decimal.new(0)
    field :settled_at, :utc_datetime_usec
    # Hosted (Clay.FitClaims.Hosted): when the last turn command this open claim
    # was compared for was written, and the SHA-256 and object fingerprints of the
    # checkpoint read last for it.
    field :checked_turn_at, :utc_datetime_usec
    field :tree, :map
    timestamps()
  end
end
