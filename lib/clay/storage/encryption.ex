defmodule Clay.Storage.Encryption do
  @moduledoc "SSE-KMS fields shared by checkpoint POST policies, PUT and copy requests."

  def fields(config) do
    case config[:kms_key_id] do
      nil ->
        %{}

      key when is_binary(key) and byte_size(key) > 0 ->
        %{
          "x-amz-server-side-encryption" => "aws:kms",
          "x-amz-server-side-encryption-aws-kms-key-id" => key
        }
    end
  end
end
