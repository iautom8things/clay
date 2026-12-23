defmodule Clay.Projects.Record do
  @moduledoc """
  Durable project ownership, plus the agent backend, model choices and session
  ids: the agent can write every file in the project, so what decides how it runs lives here instead. `card` is what the
  projects page shows, read from the files when Clay changes them
  (`Clay.Projects.refresh_card/1`); `card_read_at` is when, in microseconds.
  `held_request` is a first message not sent yet (`Clay.Projects.hold_request/3`).
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "projects" do
    field :tenant_id, Ecto.UUID
    field :parent_id, Ecto.UUID
    field :slug, :string
    field :dir, :string
    field :agent_backend, :string
    field :agent_sessions, :map
    field :agent_settings, :map, default: %{}
    field :card, :map
    field :card_read_at, :integer
    field :held_request, :map
    timestamps(type: :utc_datetime)
  end
end
