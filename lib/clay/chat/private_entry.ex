defmodule Clay.Chat.PrivateEntry do
  @moduledoc "Control-plane user history, including pending and rejected messages."
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "private_chat_entries" do
    field :project_slug, :string
    field :entry, :map
    field :legal_hold, :boolean, default: false
    field :hold_reason, :string
  end
end
