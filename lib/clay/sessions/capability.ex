defmodule Clay.Sessions.Capability do
  @moduledoc false

  alias Clay.Sessions.Session
  alias Plug.Crypto.MessageVerifier

  @prefix "clay-session-v1:"
  @max_bytes 8192
  @uuid_fields ~w(tenant_id project_id session_id reservation_id)
  @string_fields ~w(task_arn source_ip image_digest tool_profile)
  @fields @uuid_fields ++ @string_fields ++ ["expires_at"]

  def claims(%Session{} = session) do
    %{
      "tenant_id" => session.tenant_id,
      "project_id" => session.project_id,
      "session_id" => session.id,
      "task_arn" => session.task_arn,
      "source_ip" => session.source_ip,
      "expires_at" => DateTime.to_unix(session.lease_expires_at),
      "reservation_id" => session.reservation_id,
      "image_digest" => session.image_digest,
      "tool_profile" => session.tool_profile
    }
  end

  def mint(%Session{} = session), do: mint(claims(session))

  def mint(%{"session_id" => _} = claims) do
    with {:ok, key} <- signing_key() do
      {:ok, MessageVerifier.sign(@prefix <> Jason.encode!(Map.take(claims, @fields)), key)}
    end
  end

  def verify(token) when is_binary(token) and byte_size(token) <= @max_bytes do
    with {:ok, key} <- signing_key(),
         {:ok, payload} <- verify_signature(token, key),
         {:ok, claims} <- decode(payload) do
      {:ok, claims}
    end
  end

  def verify(_), do: {:error, :invalid_signature}

  defp signing_key do
    case Application.get_env(:clay, :session_signing_key) do
      key when is_binary(key) and byte_size(key) == 32 -> {:ok, key}
      _ -> {:error, :signing_key_unavailable}
    end
  end

  defp verify_signature(token, key) do
    case MessageVerifier.verify(token, key) do
      {:ok, payload} -> {:ok, payload}
      :error -> {:error, :invalid_signature}
    end
  end

  defp decode(@prefix <> json) do
    with {:ok, claims} when is_map(claims) <- Jason.decode(json),
         true <- Enum.sort(Map.keys(claims)) == Enum.sort(@fields),
         true <-
           Enum.all?(@uuid_fields, fn field ->
             is_binary(claims[field]) and match?({:ok, _}, Ecto.UUID.cast(claims[field]))
           end),
         true <- Enum.all?(@string_fields, &(is_binary(claims[&1]) and claims[&1] != "")),
         true <- is_integer(claims["expires_at"]) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_claims}
    end
  end

  defp decode(_), do: {:error, :invalid_claims}
end
