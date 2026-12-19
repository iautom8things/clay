defmodule Clay.Byo.Credential do
  @moduledoc "A tenant's provider key, envelope-encrypted. The plaintext is never a field."
  use Ecto.Schema

  @primary_key {:tenant_id, :binary_id, autogenerate: false}
  schema "byo_credentials" do
    field :provider, Ecto.Enum, values: [:openrouter]
    field :ciphertext, :binary, redact: true
    field :wrapped_key, :binary, redact: true
    field :kms_key_id, :string
    field :connected_by, :binary_id
    timestamps(type: :utc_datetime_usec)
  end
end
