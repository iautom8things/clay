defmodule Clay.Chat.Event do
  @moduledoc false
  use Ecto.Schema

  schema "chat_events" do
    field :project_id, Ecto.UUID
    field :event_id, :string
    field :entry, :map
    field :draft, :boolean, default: false
    field :legal_hold, :boolean, default: false
    field :hold_reason, :string
  end
end
