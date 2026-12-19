defmodule Clay.Sandbox.Bootstrap do
  @moduledoc false

  def issue do
    with {:ok, key} <- key() do
      token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
      iv = :crypto.strong_rand_bytes(12)

      {encrypted, tag} =
        :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, token, "clay-bootstrap-v1", true)

      {:ok, %{hash: hash(token), ciphertext: iv <> tag <> encrypted}}
    end
  end

  def decrypt(<<iv::binary-size(12), tag::binary-size(16), encrypted::binary>>) do
    with {:ok, key} <- key(),
         token when is_binary(token) <-
           :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key,
             iv,
             encrypted,
             "clay-bootstrap-v1",
             tag,
             false
           ) do
      {:ok, token}
    else
      _ -> {:error, :bootstrap_key_unavailable}
    end
  end

  def hash(token), do: :crypto.hash(:sha256, token)

  defp key do
    case Application.get_env(:clay, :session_signing_key) do
      key when is_binary(key) and byte_size(key) == 32 ->
        {:ok, :crypto.mac(:hmac, :sha256, key, "clay-bootstrap-encryption-v1")}

      _ ->
        {:error, :bootstrap_key_unavailable}
    end
  end
end
