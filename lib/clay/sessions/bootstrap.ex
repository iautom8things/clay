defmodule Clay.Sessions.Bootstrap do
  @moduledoc "Single-use task credentials. Only their hashes are stored in Postgres."

  alias Clay.Sessions.{Capability, Session}

  @doc "Builds the task credential environment once, without minting a capability."
  def environment(session_id) do
    with {:ok, token} <- issue(session_id), do: {:ok, [{"CLAY_BOOTSTRAP_TOKEN", token}]}
  end

  @doc "Issues one bootstrap token per active session, valid for at most five minutes."
  def issue(session_id) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    with {:ok, id} <- Ecto.UUID.dump(session_id),
         {:ok, %{rows: [[_]]}} <-
           Clay.Repo.query(
             """
             UPDATE sessions SET bootstrap_token_hash = $2,
               bootstrap_expires_at = LEAST(lease_expires_at,
                 date_trunc('second', clock_timestamp() AT TIME ZONE 'UTC') + interval '5 minutes')
             WHERE id = $1 AND bootstrap_token_hash IS NULL AND state = 'active'
               AND lease_expires_at AT TIME ZONE 'UTC' > clock_timestamp()
             RETURNING id
             """,
             [id, :crypto.hash(:sha256, token)],
             log: false
           ) do
      {:ok, token}
    else
      :error -> {:error, :invalid_session}
      {:ok, _} -> {:error, :bootstrap_unavailable}
      {:error, _} -> {:error, :database_unavailable}
    end
  end

  @doc "Consumes the token and signs the current session bound to the actual transport peer."
  def exchange(token, peer) when is_binary(token) and byte_size(token) == 43 do
    with {:ok, bytes} when byte_size(bytes) == 32 <- Base.url_decode64(token, padding: false),
         {:ok, ip} <- Session.normalize_ip(peer) do
      transact(token, ip)
    else
      _ -> {:error, :unauthorized}
    end
  end

  def exchange(_, _), do: {:error, :unauthorized}

  defp transact(token, ip) do
    Clay.Gateway.Repo.transact(
      fn ->
        with {:ok, %{rows: [[state]]}} when is_map(state) <-
               Clay.Gateway.Repo.query(
                 "SELECT public.consume_bootstrap($1, $2)",
                 [:crypto.hash(:sha256, token), ip],
                 log: false
               ),
             {:ok, capability} <- Capability.mint(state) do
          {:ok, %{"capability" => capability, "session_id" => state["session_id"]}}
        else
          {:ok, _} -> {:error, :unauthorized}
          {:error, :signing_key_unavailable} -> {:error, :signing_key_unavailable}
          {:error, _} -> {:error, :database_unavailable}
        end
      end,
      queue: false
    )
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :database_unavailable}
  end
end
