defmodule Clay.Usage.Grant do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "usage_grants" do
    field :tenant_id, :binary_id
    field :kind, :string
    field :reference, :string
    field :credits, :decimal
    field :remaining, :decimal
    field :starts_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
  end

  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:tenant_id, :kind, :reference, :credits, :remaining, :starts_at, :expires_at])
    |> validate_required([
      :tenant_id,
      :kind,
      :reference,
      :credits,
      :remaining,
      :starts_at,
      :expires_at
    ])
    |> validate_inclusion(:kind, ~w(allowance fit top_up pack_fit trial))
    |> validate_number(:credits, greater_than: 0)
    |> validate_length(:reference, min: 1, max: 200)
    |> unique_constraint([:tenant_id, :reference])
  end
end
