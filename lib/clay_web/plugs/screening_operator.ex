defmodule ClayWeb.Plugs.ScreeningOperator do
  @moduledoc "Operator-only access until account authentication is available."
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(options), do: options

  @impl Plug
  def call(conn, _options) do
    case Application.get_env(:clay, :screening_operator_token) do
      token when is_binary(token) and byte_size(token) >= 16 ->
        conn = Plug.BasicAuth.basic_auth(conn, username: "operator", password: token)

        if conn.halted,
          do: conn,
          else: put_session(conn, "screening_operator", fingerprint(token))

      _ ->
        conn |> send_resp(404, "Not found") |> halt()
    end
  end

  def authorized?(fingerprint) when is_binary(fingerprint) do
    case Application.get_env(:clay, :screening_operator_token) do
      token when is_binary(token) and byte_size(token) >= 16 ->
        Plug.Crypto.secure_compare(fingerprint, fingerprint(token))

      _ ->
        false
    end
  end

  def authorized?(_), do: false
  defp fingerprint(token), do: :crypto.hash(:sha256, token) |> Base.encode64()
end
