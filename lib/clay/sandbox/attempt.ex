defmodule Clay.Sandbox.Attempt do
  @moduledoc "Durable launch uncertainty, pinned request and irreversible stop intent."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  schema "sandbox_attempts" do
    field :user_id, Ecto.UUID
    field :tenant_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :reservation_id, Ecto.UUID
    field :kind, Ecto.Enum, values: [:design, :export]
    field :speculative, :boolean, default: false
    field :adapter, Ecto.Enum, values: [:docker, :ecs]
    field :image_digest, :string
    field :request, :map
    field :bootstrap_ciphertext, :binary, redact: true
    field :bootstrap_hash, :binary, redact: true
    # When the launcher handed the token's hash to the session it opened; the
    # gateway's exchange consumes it there.
    field :bootstrap_consumed_at, :utc_datetime_usec

    field :state, Ecto.Enum,
      values: [:admitted, :launch_unknown, :running, :stopping, :stopped, :cancelled]

    field :task_ids, {:array, :string}, default: []
    field :stop_requested_at, :utc_datetime_usec
    field :lease_expires_at, :utc_datetime
    field :last_activity_at, :utc_datetime_usec
    field :launched_at, :utc_datetime_usec
    field :terminal_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
