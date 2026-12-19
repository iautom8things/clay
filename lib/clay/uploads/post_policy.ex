defmodule Clay.Uploads.PostPolicy do
  @moduledoc """
  S3 Signature V4 POST policies with an exact staging key and a byte ceiling.
  Image policies also require a SHA-256 checksum: the browser adds
  `x-amz-checksum-sha256` from the file, S3 rejects bytes that don't match it,
  and a later HEAD reads it back (`Clay.FitClaims.Hosted`). Larger meshes and
  STEP files skip it, so phones don't read them whole into memory to hash.
  """

  @doc "Signs locally using caller-supplied short-lived credentials. Makes no AWS calls."
  def sign(config, scope, name, now \\ DateTime.utc_now()) do
    with {:ok, limit} <- Clay.Uploads.byte_limit(name),
         true <- is_binary(scope) and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, scope),
         true <- valid_config?(config) do
      date = Calendar.strftime(now, "%Y%m%d")
      timestamp = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
      credential = "#{config.access_key_id}/#{date}/#{config.region}/s3/aws4_request"
      key = "staging/#{scope}/#{Ecto.UUID.generate()}#{String.downcase(Path.extname(name))}"

      fields = %{
        "key" => key,
        "x-amz-algorithm" => "AWS4-HMAC-SHA256",
        "x-amz-credential" => credential,
        "x-amz-date" => timestamp,
        "success_action_status" => "204"
      }

      checksum? = Clay.Uploads.image_type?(name)

      fields =
        if checksum?, do: Map.put(fields, "x-amz-checksum-algorithm", "SHA256"), else: fields

      fields =
        if config[:session_token],
          do: Map.put(fields, "x-amz-security-token", config.session_token),
          else: fields

      policy =
        %{
          expiration: now |> DateTime.add(300, :second) |> DateTime.to_iso8601(),
          conditions:
            [%{"bucket" => config.bucket}, ["content-length-range", 1, limit]] ++
              if(checksum?, do: [["starts-with", "$x-amz-checksum-sha256", ""]], else: []) ++
              Enum.map(fields, fn {key, value} -> %{key => value} end)
        }
        |> Jason.encode!()
        |> Base.encode64()

      signing_key =
        ("AWS4" <> config.secret_access_key)
        |> hmac(date)
        |> hmac(config.region)
        |> hmac("s3")
        |> hmac("aws4_request")

      fields =
        fields
        |> Map.put("policy", policy)
        |> Map.put("x-amz-signature", signing_key |> hmac(policy) |> Base.encode16(case: :lower))

      {:ok, %{url: url(config), fields: fields}}
    else
      _ -> {:error, "Invalid hosted upload policy configuration"}
    end
  end

  @doc "The bucket's regional virtual-hosted URL, which browsers POST to."
  def url(%{bucket: bucket, region: region}), do: "https://#{bucket}.s3.#{region}.amazonaws.com"

  defp valid_config?(config) when is_map(config) do
    Enum.all?(~w(bucket region access_key_id secret_access_key)a, fn key ->
      is_binary(config[key]) and config[key] != ""
    end) and Regex.match?(~r/\A[a-z0-9][a-z0-9.-]+[a-z0-9]\z/, config.bucket) and
      Regex.match?(~r/\A[a-z0-9-]+\z/, config.region)
  end

  defp valid_config?(_), do: false
  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
end
