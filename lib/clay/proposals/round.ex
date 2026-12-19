defmodule Clay.Proposals.Round do
  @moduledoc "A request, its independent contenders and the person's verdict."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "proposal_rounds" do
    belongs_to :project, Clay.Projects.Record
    field :request, :string
    field :images, {:array, :string}, default: []
    field :baseline, :map, default: %{}
    field :picked_proposal_id, Ecto.UUID
    field :picked_at, :utc_datetime_usec
    field :pick_state, :string
    field :pick_error, :string
    field :before_revision, :integer
    field :pick_data, :map, default: %{}
    field :cancelled_at, :utc_datetime_usec
    field :swept_at, :utc_datetime_usec
    has_many :proposals, Clay.Proposals.Proposal
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc """
  Whether nobody has picked, stopped or saved the round. `open_rounds/1` in
  Clay.Proposals asks the same in a query.
  """
  def open?(%__MODULE__{picked_at: nil, cancelled_at: nil, swept_at: nil}), do: true
  def open?(%__MODULE__{}), do: false

  @doc """
  The letter a proposal goes by in its round, from its `index` among all the
  round's proposals: A for the first. The Take tray, the stage tiles and the
  agent's briefing all letter proposals here.
  """
  def letter(index), do: <<?A + index>>
end
