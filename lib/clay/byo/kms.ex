defmodule Clay.Byo.Kms do
  @moduledoc """
  Data keys for envelope encryption. The configured adapter wraps each key under a
  master key that never leaves it, bound to an encryption context.
  """

  @type context :: %{optional(String.t()) => String.t()}
  @type data_key :: %{plaintext: binary(), wrapped: binary(), key_id: String.t()}

  @callback generate_data_key(context(), keyword()) :: {:ok, data_key()} | {:error, term()}
  @callback decrypt(binary(), context(), keyword()) :: {:ok, binary()} | {:error, term()}

  def generate_data_key(context) do
    with {:ok, {adapter, options}} <- adapter(), do: adapter.generate_data_key(context, options)
  end

  @doc "Unwraps a data key under the key that wrapped it, not the one configured now."
  def decrypt(wrapped, context, key_id) do
    with {:ok, {adapter, options}} <- adapter(),
         do: adapter.decrypt(wrapped, context, Keyword.put(options, :key_id, key_id))
  end

  @doc "True when the deployment has a usable key service for BYO credentials."
  def configured?, do: match?({:ok, _}, adapter())

  defp adapter do
    options = Application.get_env(:clay, :byo_kms, [])

    case options[:adapter] do
      Clay.Byo.Kms.Aws ->
        {:ok, {Clay.Byo.Kms.Aws, options}}

      Clay.Byo.Kms.Local ->
        if Clay.Hosted.enabled?(),
          do: {:error, :kms_unavailable},
          else: {:ok, {Clay.Byo.Kms.Local, options}}

      _ ->
        {:error, :kms_unavailable}
    end
  end
end
