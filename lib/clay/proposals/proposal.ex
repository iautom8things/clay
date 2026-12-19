defmodule Clay.Proposals.Proposal do
  @moduledoc "One contender and the measurements from its latest turn."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "proposals" do
    belongs_to :round, Clay.Proposals.Round
    field :project_id, Ecto.UUID
    field :project, :any, virtual: true
    field :backend, :string
    field :model, :string
    field :effort, :string

    field :state, Ecto.Enum,
      values: [:queued, :running, :done, :failed, :stopped],
      default: :queued

    field :metrics, :map, default: %{}
    field :failure, :string
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
