defmodule Clay.Accounts.Tenant do
  @moduledoc "A personal workspace identity, created with each account."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "tenants" do
    field :settings, :map, default: %{}
    field :settings_imported, :boolean, default: false
    timestamps(type: :utc_datetime)
  end
end
