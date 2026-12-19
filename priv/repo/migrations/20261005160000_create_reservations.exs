defmodule Clay.Repo.Migrations.CreateReservations do
  use Ecto.Migration

  def change do
    create table(:reservations) do
      add :email, :string, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:reservations, [:email])
  end
end
