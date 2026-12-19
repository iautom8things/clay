defmodule Clay.Chat.Log do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:project_id, :binary_id, autogenerate: false}
  schema "chat_logs" do
    field :active, :boolean, default: false
    field :turn_started_at, :utc_datetime_usec
  end

  def interrupted?(%__MODULE__{active: false}, _booted_at), do: false
  def interrupted?(%__MODULE__{turn_started_at: nil}, _booted_at), do: true
  def interrupted?(%__MODULE__{}, nil), do: true

  def interrupted?(%__MODULE__{turn_started_at: started_at}, booted_at),
    do: DateTime.before?(started_at, booted_at)
end
