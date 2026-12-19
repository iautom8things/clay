defmodule Clay.KillSwitch.State do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :integer, autogenerate: false}
  schema "kill_switch" do
    field :closed, :boolean, default: false
    field :activated_at, :utc_datetime_usec
    field :activated_by, Ecto.UUID
  end
end
