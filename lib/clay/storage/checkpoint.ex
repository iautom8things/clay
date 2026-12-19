defmodule Clay.Storage.Checkpoint do
  @moduledoc "A promoted checkpoint version. Identical content shares an object."
  use Ecto.Schema

  schema "checkpoints" do
    field :project_id, Ecto.UUID
    field :version, :integer
    field :sha256, :string
    field :size, :integer
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
