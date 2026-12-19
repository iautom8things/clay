defmodule Clay.Screening.Policy do
  @moduledoc """
  Shadow/enforce modes, `mode` for chat and `gateway_mode` for the gateway,
  and the categories that hold when they can't be checked (weapons and minors
  always do).
  """
  use Ecto.Schema
  import Ecto.Changeset
  alias Clay.Screening.Categories

  schema "screening_policies" do
    field :mode, :string, default: "shadow"
    field :gateway_mode, :string, default: "shadow"
    field :fail_closed, {:array, :string}, default: Categories.mandatory()
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(policy, attrs) do
    policy
    |> cast(attrs, [:mode, :gateway_mode, :fail_closed])
    |> validate_required([:mode, :gateway_mode, :fail_closed])
    |> validate_inclusion(:mode, ~w(shadow enforce))
    |> validate_inclusion(:gateway_mode, ~w(shadow enforce))
    |> validate_subset(:fail_closed, Categories.keys())
    |> validate_change(:fail_closed, fn :fail_closed, keys ->
      if Enum.all?(Categories.mandatory(), &(&1 in keys)),
        do: [],
        else: [fail_closed: "weapons and minors must always fail closed"]
    end)
  end
end
