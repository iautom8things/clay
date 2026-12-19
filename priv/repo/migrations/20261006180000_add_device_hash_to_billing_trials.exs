defmodule Clay.Repo.Migrations.AddDeviceHashToBillingTrials do
  use Ecto.Migration

  def change do
    alter table(:billing_trials) do
      add :device_hash, :text
    end

    create index(:billing_trials, [:device_hash])
  end
end
