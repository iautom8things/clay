defmodule ClayWeb.UserAuth do
  use ClayWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  alias Clay.Accounts
  alias Clay.Accounts.Scope

  @max_cookie_age_in_days 14
  @remember_me_cookie "_clay_web_user_remember_me"
  @remember_me_options [
    sign: true,
    max_age: @max_cookie_age_in_days * 24 * 60 * 60,
    same_site: "Lax"
  ]

  @session_reissue_age_in_days 7

  @doc "Logs the user in."
  def log_in_user(conn, user, params \\ %{}) do
    user_return_to = get_session(conn, :user_return_to)

    conn
    |> create_session(user, params)
    |> delete_session(:user_return_to)
    |> redirect(to: user_return_to || signed_in_path(conn))
  end

  @doc "Logs the user out."
  def log_out_user(conn) do
    {:ok, tokens} = Accounts.revoke_user_session(get_session(conn, :user_token))

    disconnect_session_topics([
      get_session(conn, :live_socket_id) | Enum.map(tokens, &user_session_topic(&1.token))
    ])

    conn
    |> renew_session(nil)
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
    |> redirect(to: ~p"/users/log-in")
  end

  @doc "Authenticates the user by looking into the session and remember me token."
  def fetch_current_scope_for_user(conn, _opts) do
    with {token, conn} <- ensure_user_token(conn),
         {user, token_inserted_at} <- Accounts.get_user_by_session_token(token) do
      conn
      |> assign(:current_scope, Scope.for_user(user))
      |> maybe_reissue_user_session_token(token, token_inserted_at)
    else
      nil -> anonymous_or_local_owner(conn)
    end
  end

  # Local Clay has one trusted user, so it signs in as that owner instead of asking.
  defp anonymous_or_local_owner(conn) do
    if Application.get_env(:clay, :local_owner, false) and not Clay.Hosted.enabled?() do
      user = Accounts.local_owner!()

      conn
      |> put_token_in_session(Accounts.generate_user_session_token(user))
      |> assign(:current_scope, Scope.for_user(user))
    else
      assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  defp ensure_user_token(conn) do
    if token = get_session(conn, :user_token) do
      {token, conn}
    else
      conn = fetch_cookies(conn, signed: [@remember_me_cookie])

      if token = conn.cookies[@remember_me_cookie] do
        {token, conn |> put_token_in_session(token) |> put_session(:user_remember_me, true)}
      else
        nil
      end
    end
  end

  defp maybe_reissue_user_session_token(conn, token, token_inserted_at) do
    token_age = DateTime.diff(DateTime.utc_now(:second), token_inserted_at, :day)

    if token_age >= @session_reissue_age_in_days do
      case Accounts.reissue_user_session_token(token) do
        {:ok, replacement} ->
          params =
            if get_session(conn, :user_remember_me), do: %{"remember_me" => "true"}, else: %{}

          conn
          |> put_token_in_session(replacement)
          |> maybe_write_remember_me_cookie(replacement, params)

        {:error, :not_found} ->
          conn
          |> renew_session(nil)
          |> assign(:current_scope, nil)
          |> clear_remember_me()
      end
    else
      conn
    end
  end

  defp create_session(conn, user, params) do
    {:ok, tokens} = Accounts.revoke_user_session(get_session(conn, :user_token))
    disconnect_sessions(tokens)
    token = Accounts.generate_user_session_token(user)

    conn
    |> renew_session(user)
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params)
  end

  defp renew_session(conn, user) when conn.assigns.current_scope.user.id == user.id do
    conn
  end

  defp renew_session(conn, _user) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}),
    do: write_remember_me_cookie(conn, token)

  defp maybe_write_remember_me_cookie(conn, _token, _params), do: clear_remember_me(conn)

  defp clear_remember_me(conn) do
    conn
    |> delete_session(:user_remember_me)
    |> delete_resp_cookie(@remember_me_cookie, @remember_me_options)
  end

  defp write_remember_me_cookie(conn, token) do
    conn
    |> put_session(:user_remember_me, true)
    |> put_resp_cookie(@remember_me_cookie, token, @remember_me_options)
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, user_session_topic(token))
  end

  @doc "Disconnects existing sockets for the given tokens."
  def disconnect_sessions(tokens) do
    tokens |> Enum.map(&user_session_topic(&1.token)) |> disconnect_session_topics()
  end

  defp disconnect_session_topics(topics) do
    topics
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.each(&ClayWeb.Endpoint.broadcast(&1, "disconnect", %{}))
  end

  defp user_session_topic(token), do: "users_sessions:#{Base.url_encode64(token)}"

  @doc "Handles mounting and authenticating the current_scope in LiveViews."
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope && socket.assigns.current_scope.user do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, "Sign in to open your projects")
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      {user, _} =
        if user_token = session["user_token"] do
          Accounts.get_user_by_session_token(user_token)
        end || {nil, nil}

      Scope.for_user(user)
    end)
  end

  @doc "Returns the path to redirect to after log in."
  def signed_in_path(_), do: ~p"/"

  @doc "Plug for routes that require the user to be authenticated."
  def require_authenticated_user(conn, _opts) do
    if conn.assigns.current_scope && conn.assigns.current_scope.user do
      conn
    else
      conn
      |> put_flash(:error, "Sign in to open your projects")
      |> maybe_store_return_to()
      |> redirect(to: ~p"/users/log-in")
      |> halt()
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn
end
