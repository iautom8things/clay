defmodule ClayWeb.Plugs.AuthRateLimit do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn
  alias Clay.{Admission, Accounts}
  alias Clay.Accounts.Scope

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if Clay.Hosted.owner_mode?() do
      conn
    else
      with :ok <- Admission.check_auth_ip(ClayWeb.ClientIP.from_conn(conn)),
           :ok <- Admission.check_auth_account(verified_scope(conn)) do
        conn
      else
        {:error, {:rate_limited, seconds} = reason} ->
          conn
          |> put_resp_header("retry-after", Integer.to_string(seconds))
          |> send_resp(429, Admission.message(reason))
          |> halt()
      end
    end
  end

  defp verified_scope(conn) do
    case conn.params do
      %{"user" => %{"token" => token}} when is_binary(token) ->
        Scope.for_user(Accounts.get_user_by_magic_link_token(token))

      _ ->
        nil
    end
  end
end
