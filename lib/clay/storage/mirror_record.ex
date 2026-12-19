defmodule Clay.Storage.MirrorRecord do
  @moduledoc """
  A hosted project's mirror on control: the bytes it charges against the
  mirror budget and when it was last opened or mirrored (`Clay.Storage.Mirror`).
  """
  use Ecto.Schema

  @primary_key {:project_id, :binary_id, autogenerate: false}
  schema "project_mirrors" do
    field :bytes, :integer
    field :opened_at, :utc_datetime_usec
  end
end
