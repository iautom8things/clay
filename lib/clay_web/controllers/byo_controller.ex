defmodule ClayWeb.ByoController do
  use ClayWeb, :controller
  alias Clay.Byo

  @salt "byo openrouter pkce"
  @max_age 600

  def start(conn, _params) do
    scope = conn.assigns.current_scope

    case Byo.authorize(scope, url(~p"/byo/openrouter/callback")) do
      {:ok, %{url: url, verifier: verifier, state: state}} ->
        pending =
          Plug.Crypto.encrypt(conn.secret_key_base, @salt, %{
            state: state,
            verifier: verifier,
            user_id: scope.user.id
          })

        conn
        |> put_session(:byo_openrouter, pending)
        |> redirect(external: url)

      _ ->
        back(conn, :error, "OpenRouter keys aren't available right now.")
    end
  end

  def callback(conn, %{"code" => code, "state" => state})
      when is_binary(code) and is_binary(state) do
    scope = conn.assigns.current_scope
    pending = pending(conn, scope)
    conn = delete_session(conn, :byo_openrouter)

    with {:ok, pending} <- pending,
         true <- Plug.Crypto.secure_compare(pending.state, state),
         {:ok, _} <- Byo.connect(scope, code, pending.verifier) do
      back(conn, :info, "OpenRouter connected")
    else
      _ -> back(conn, :error, "OpenRouter didn't connect. Start again from this page.")
    end
  end

  def callback(conn, _params) do
    conn
    |> delete_session(:byo_openrouter)
    |> back(:error, "OpenRouter didn't connect. Start again from this page.")
  end

  defp pending(conn, scope) do
    with token when is_binary(token) <- get_session(conn, :byo_openrouter),
         {:ok, %{user_id: user_id} = pending} when user_id == scope.user.id <-
           Plug.Crypto.decrypt(conn.secret_key_base, @salt, token, max_age: @max_age) do
      {:ok, pending}
    else
      _ -> {:error, :invalid_state}
    end
  end

  defp back(conn, kind, message),
    do: conn |> put_flash(kind, message) |> redirect(to: ~p"/usage")
end
