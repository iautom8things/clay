defmodule ClayWeb.ChatGPTController do
  use ClayWeb, :controller

  alias Clay.ChatGPT

  def start(conn, params) do
    account = if params["account"] == "new", do: :new, else: :saved

    case ChatGPT.authorize(url(~p"/auth/callback"), account) do
      {:ok, url} -> redirect(conn, external: url)
      {:error, _} -> back(conn, :error, "Sign in with ChatGPT isn't available here.")
    end
  end

  def callback(conn, params) do
    case ChatGPT.complete(params) do
      :ok ->
        back(conn, :info, "Signed in with ChatGPT")

      {:error, :no_plan_usage} ->
        back(conn, :error, "ChatGPT didn't grant plan usage. Plus and Pro plans can share it.")

      {:error, :account_mismatch} ->
        back(
          conn,
          :error,
          "ChatGPT signed in a different account. To switch, choose Use a different account."
        )

      {:error, _} ->
        back(conn, :error, "ChatGPT sign-in didn't finish. Start again from this page.")
    end
  end

  defp back(conn, kind, message),
    do: conn |> put_flash(kind, message) |> redirect(to: ~p"/usage")
end
