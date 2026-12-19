defmodule Clay.Screening.Audit do
  @moduledoc """
  What the screening operator did and when: a gateway stop released
  (`"release_session"`, with whether its session reopened) or a mode or
  fail-closed change (`"policy"`, each changed field as `[before, after]`).
  `user_id` is the signed-in account, when there is one. Rows are only
  ever inserted.
  """
  use Ecto.Schema

  schema "screening_audit_events" do
    field :action, :string
    field :decision_id, :integer
    field :session_id, Ecto.UUID
    field :user_id, Ecto.UUID
    field :detail, :map, default: %{}
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
