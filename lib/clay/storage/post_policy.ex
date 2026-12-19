defmodule Clay.Storage.PostPolicy do
  @moduledoc "Exact-key checkpoint POST policies with a byte ceiling and a verified SHA-256."

  def sign(config, key, limit, sha, url) do
    with true <- Clay.Storage.valid_key?(key) and is_integer(limit) and limit > 0,
         {:ok, digest} when byte_size(digest) == 32 <- Base.decode16(sha, case: :lower) do
      now = DateTime.utc_now()
      date = Calendar.strftime(now, "%Y%m%d")

      fields = %{
        "key" => key,
        "x-amz-algorithm" => "AWS4-HMAC-SHA256",
        "x-amz-credential" => "#{config.access_key_id}/#{date}/#{config.region}/s3/aws4_request",
        "x-amz-date" => Calendar.strftime(now, "%Y%m%dT%H%M%SZ"),
        "x-amz-checksum-algorithm" => "SHA256",
        "x-amz-checksum-sha256" => Base.encode64(digest),
        "success_action_status" => "204"
      }

      fields =
        if config[:session_token],
          do: Map.put(fields, "x-amz-security-token", config.session_token),
          else: fields

      fields = Map.merge(fields, Clay.Storage.Encryption.fields(config))

      policy =
        %{
          expiration: now |> DateTime.add(300, :second) |> DateTime.to_iso8601(),
          conditions:
            [%{"bucket" => config.bucket}, ["content-length-range", 1, limit]] ++
              Enum.map(fields, fn {key, value} -> %{key => value} end)
        }
        |> Jason.encode!()
        |> Base.encode64()

      signing_key =
        Enum.reduce(
          [date, config.region, "s3", "aws4_request"],
          "AWS4" <> config.secret_access_key,
          &hmac(&2, &1)
        )

      {:ok,
       %{
         url: url,
         fields:
           fields
           |> Map.put("policy", policy)
           |> Map.put(
             "x-amz-signature",
             signing_key |> hmac(policy) |> Base.encode16(case: :lower)
           )
       }}
    else
      _ -> {:error, :invalid_policy}
    end
  end

  defp hmac(key, value), do: :crypto.mac(:hmac, :sha256, key, value)
end
