defmodule Clay.Jobs.Record do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "jobs" do
    field :project_id, Ecto.UUID
    field :kind, :string
    field :stage, :string, default: "starting"
    field :fraction, :float
    field :status, Ecto.Enum, values: [:running, :done, :error], default: :running
    field :message, :string
    field :dismissed, :boolean, default: false
    field :oban_id, :integer
    timestamps(type: :utc_datetime_usec)
  end
end
