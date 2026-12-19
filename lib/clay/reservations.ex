defmodule Clay.Reservations do
  @moduledoc "Free founder interest, with one confirmation job per address."

  alias Clay.Repo
  alias Clay.Reservations.{Confirmation, Reservation}

  def change(attrs \\ %{}), do: Reservation.changeset(%Reservation{}, attrs)

  def reserve(attrs) do
    Ecto.Multi.new()
    |> Ecto.Multi.insert(:reservation, change(attrs),
      on_conflict: :nothing,
      conflict_target: :email
    )
    |> Ecto.Multi.run(:confirmation, fn _repo, %{reservation: reservation} ->
      if reservation.id do
        %{reservation_id: reservation.id} |> Confirmation.new() |> Oban.insert()
      else
        {:ok, :already_reserved}
      end
    end)
    |> Repo.transaction()
    |> case do
      {:ok, _} -> :ok
      {:error, :reservation, changeset, _} -> {:error, changeset}
      {:error, _, _, _} -> {:error, :unavailable}
    end
  end
end
