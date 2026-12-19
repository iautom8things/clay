defmodule ClayWeb.UserSessionController do
  use ClayWeb, :controller

  alias Clay.Accounts
  alias ClayWeb.UserAuth

  plug ClayWeb.Plugs.AuthRateLimit when action == :create

  def create(conn, %{"user" => %{"token" => token} = params}) when is_binary(token) do
    case Accounts.login_user_by_magic_link(token) do
      {:ok, {user, expired}} ->
        UserAuth.disconnect_sessions(expired)

        conn
        |> put_flash(:info, "Signed in")
        |> UserAuth.log_in_user(user, params)

      {:error, :not_found} ->
        invalid_link(conn)

      {:error, _} ->
        conn
        |> put_flash(:error, "Sign-in is temporarily unavailable. Try this link again.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  def create(conn, _params), do: invalid_link(conn)

  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Signed out")
    |> UserAuth.log_out_user()
  end

  defp invalid_link(conn) do
    conn
    |> put_flash(:error, "Link expired or used. Try again.")
    |> redirect(to: ~p"/users/log-in")
  end
end
