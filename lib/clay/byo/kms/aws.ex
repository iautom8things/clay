defmodule Clay.Byo.Kms.Aws do
  @moduledoc "AWS KMS GenerateDataKey and Decrypt over SigV4. Bodies are never logged."
  @behaviour Clay.Byo.Kms

  @impl Clay.Byo.Kms
  def generate_data_key(context, options) do
    with {:ok, key_id} <- key_id(options),
         {:ok, %{"Plaintext" => plaintext, "CiphertextBlob" => wrapped, "KeyId" => arn}} <-
           call(
             "GenerateDataKey",
             %{"KeyId" => key_id, "KeySpec" => "AES_256", "EncryptionContext" => context},
             options
           ),
         {:ok, <<_::binary-32>> = plaintext} <- Base.decode64(plaintext),
         {:ok, wrapped} <- Base.decode64(wrapped) do
      {:ok, %{plaintext: plaintext, wrapped: wrapped, key_id: arn}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :kms_invalid_response}
    end
  end

  @impl Clay.Byo.Kms
  def decrypt(wrapped, context, options) do
    with {:ok, key_id} <- key_id(options),
         {:ok, %{"Plaintext" => plaintext}} <-
           call(
             "Decrypt",
             %{
               "KeyId" => key_id,
               "CiphertextBlob" => Base.encode64(wrapped),
               "EncryptionContext" => context
             },
             options
           ),
         {:ok, <<_::binary-32>> = plaintext} <- Base.decode64(plaintext) do
      {:ok, plaintext}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :kms_invalid_response}
    end
  end

  defp call(action, body, options) do
    with region when is_binary(region) <- options[:region],
         true <- Regex.match?(~r/\A[a-z0-9-]+\z/, region),
         {:ok, signing} <-
           Clay.AWS.sigv4(credentials: options[:credentials], region: region, service: :kms) do
      request(action, body, region, signing, options)
    else
      _ -> {:error, :kms_unavailable}
    end
  end

  defp request(action, body, region, signing, options) do
    result =
      Req.post(
        "https://kms.#{region}.amazonaws.com/",
        Keyword.take(options[:request_options] || [], [:plug]) ++
          [
            headers: [
              {"content-type", "application/x-amz-json-1.1"},
              {"x-amz-target", "TrentService." <> action}
            ],
            body: Jason.encode!(body),
            aws_sigv4: signing,
            retry: false,
            redirect: false,
            decode_body: false,
            receive_timeout: to_timeout(second: 5),
            connect_options: [timeout: to_timeout(second: 5)]
          ]
      )

    case result do
      {:ok, %{status: 200, body: response}} ->
        case Jason.decode(response) do
          {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
          _ -> {:error, :kms_invalid_response}
        end

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :kms_denied}

      _ ->
        {:error, :kms_unavailable}
    end
  end

  defp key_id(options) do
    case options[:key_id] do
      key when is_binary(key) and key != "" -> {:ok, key}
      _ -> {:error, :kms_unavailable}
    end
  end
end
