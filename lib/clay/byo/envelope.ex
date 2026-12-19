defmodule Clay.Byo.Envelope do
  @moduledoc """
  Envelope encryption for BYO keys: a fresh KMS data key per write, AES-256-GCM,
  and the tenant bound into both the KMS encryption context and the GCM AAD.
  """

  alias Clay.Byo.Kms

  def encrypt(plaintext, tenant_id, provider) when is_binary(plaintext) do
    context = context(tenant_id, provider)

    with {:ok, %{plaintext: key, wrapped: wrapped, key_id: key_id}} <-
           Kms.generate_data_key(context) do
      iv = :crypto.strong_rand_bytes(12)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, aad(context), true)

      {:ok, %{ciphertext: iv <> tag <> ciphertext, wrapped_key: wrapped, kms_key_id: key_id}}
    end
  end

  def decrypt(%{ciphertext: <<iv::binary-12, tag::binary-16, ciphertext::binary>>} = sealed) do
    context = context(sealed.tenant_id, sealed.provider)

    with {:ok, key} <- Kms.decrypt(sealed.wrapped_key, context, sealed.kms_key_id) do
      case :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             key,
             iv,
             ciphertext,
             aad(context),
             tag,
             false
           ) do
        plaintext when is_binary(plaintext) -> {:ok, plaintext}
        :error -> {:error, :credential_corrupt}
      end
    end
  end

  def decrypt(_), do: {:error, :credential_corrupt}

  defp context(tenant_id, provider),
    do: %{"purpose" => "clay-byo", "tenant_id" => tenant_id, "provider" => to_string(provider)}

  defp aad(context), do: "clay-byo:v1:" <> context["provider"] <> ":" <> context["tenant_id"]
end
