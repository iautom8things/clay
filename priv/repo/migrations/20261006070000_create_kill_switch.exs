defmodule Clay.Repo.Migrations.CreateKillSwitch do
  use Ecto.Migration

  def change do
    create table(:kill_switch, primary_key: false) do
      add :id, :integer, primary_key: true
      add :closed, :boolean, null: false, default: false
      add :activated_at, :utc_datetime_usec
      add :activated_by, :binary_id
    end

    create constraint(:kill_switch, :kill_switch_singleton, check: "id = 1")

    execute "INSERT INTO kill_switch (id, closed) VALUES (1, false)",
            "DELETE FROM kill_switch WHERE id = 1"
  end
end
