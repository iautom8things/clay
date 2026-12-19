defmodule Clay.Byo.Seal do
  @moduledoc """
  Seals a session's provider key to the gateway's X25519 public key. The control
  plane holds only the public key, so a sealed value at rest in `sessions` opens
  nowhere but the gateway, and only for the session it was sealed for.
  """

  @version 1
  @info "clay-byo-session-v1"

  def seal(plaintext, session_id, public_key \\ public_key())

  def seal(plaintext, session_id, <<_::binary-32>> = public_key) when is_binary(plaintext) do
    {ephemeral_public, ephemeral_private} = :crypto.generate_key(:ecdh, :x25519)

    key =
      derive(
        :crypto.compute_key(:ecdh, public_key, ephemeral_private, :x25519),
        ephemeral_public,
        public_key
      )

    iv = :crypto.strong_rand_bytes(12)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, session_id, true)

    {:ok, <<@version, ephemeral_public::binary, iv::binary, tag::binary, ciphertext::binary>>}
  end

  def seal(_, _, _), do: {:error, :seal_unavailable}

  def open(sealed, session_id, private_key \\ private_key())

  def open(
        <<@version, ephemeral_public::binary-32, iv::binary-12, tag::binary-16,
          ciphertext::binary>>,
        session_id,
        <<_::binary-32>> = private_key
      )
      when is_binary(session_id) do
    {public_key, _} = :crypto.generate_key(:ecdh, :x25519, private_key)
    shared = :crypto.compute_key(:ecdh, ephemeral_public, private_key, :x25519)
    key = derive(shared, ephemeral_public, public_key)

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, session_id, tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> {:error, :credential_unavailable}
    end
  rescue
    ErlangError -> {:error, :credential_unavailable}
  end

  def open(_, _, _), do: {:error, :credential_unavailable}

  @doc "Generates a keypair for deployment: `{public_base64, private_base64}`."
  def generate_keypair do
    {public, private} = :crypto.generate_key(:ecdh, :x25519)
    {Base.encode64(public), Base.encode64(private)}
  end

  defp derive(shared, ephemeral_public, public_key),
    do: :crypto.mac(:hmac, :sha256, shared, @info <> ephemeral_public <> public_key)

  defp public_key, do: Application.get_env(:clay, :byo_gateway_public_key)
  defp private_key, do: Application.get_env(:clay, :gateway_credential_private_key)
end
