defmodule Clay.Screening.Decision do
  @moduledoc "Screening evidence and human labels. Provider payloads and credentials are never stored."
  use Ecto.Schema

  schema "screen_decisions" do
    field :project_slug, :string
    field :message_id, :string
    field :session_id, Ecto.UUID
    field :request_id, Ecto.UUID
    field :source, :string, default: "chat"
    field :image_count, :integer, default: 0
    field :text, :string
    field :mode, :string
    field :account_kind, :string
    field :categories, :map
    field :providers, :map
    field :action, :string
    field :review_required, :boolean
    field :review_label, :string
    field :reviewed_at, :utc_datetime_usec
    field :review_requested_at, :utc_datetime_usec
    field :released_at, :utc_datetime_usec
    field :checks_finished, :boolean, default: true
    field :legal_hold, :boolean, default: false
    field :hold_reason, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
