defmodule Clay.Byo.Kms.Local do
  @moduledoc "Local stand-in for KMS, refused in hosted mode. Wraps data keys under a configured key."
  @behaviour Clay.Byo.Kms

  @impl Clay.Byo.Kms
  def generate_data_key(context, options) do
    with {:ok, master} <- master(options) do
      plaintext = :crypto.strong_rand_bytes(32)
      {:ok, %{plaintext: plaintext, wrapped: wrap(master, plaintext, context), key_id: "local"}}
    end
  end

  @impl Clay.Byo.Kms
  def decrypt(<<iv::binary-12, tag::binary-16, ciphertext::binary>>, context, options) do
    with {:ok, master} <- master(options) do
      case :crypto.crypto_one_time_aead(
             :aes_256_gcm,
             master,
             iv,
             ciphertext,
             aad(context),
             tag,
             false
           ) do
        plaintext when is_binary(plaintext) -> {:ok, plaintext}
        :error -> {:error, :kms_denied}
      end
    end
  end

  def decrypt(_, _, _), do: {:error, :kms_denied}

  defp wrap(master, plaintext, context) do
    iv = :crypto.strong_rand_bytes(12)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, master, iv, plaintext, aad(context), true)

    iv <> tag <> ciphertext
  end

  defp aad(context), do: context |> Enum.sort() |> Enum.map(&Tuple.to_list/1) |> Jason.encode!()

  defp master(options) do
    case options[:master_key] do
      <<_::binary-32>> = key -> {:ok, key}
      _ -> {:error, :kms_unavailable}
    end
  end
end
