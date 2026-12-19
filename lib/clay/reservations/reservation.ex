defmodule Clay.Reservations.Reservation do
  use Ecto.Schema
  import Ecto.Changeset

  schema "reservations" do
    field :email, :string
    timestamps(type: :utc_datetime)
  end

  def changeset(reservation, attrs) do
    reservation
    |> cast(attrs, [:email])
    |> update_change(:email, &(String.trim(&1) |> String.downcase()))
    |> validate_required([:email])
    |> validate_length(:email, max: 254)
    |> validate_format(:email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/,
      message: "Enter an email address like you@example.com"
    )
    |> unique_constraint(:email)
  end
end
