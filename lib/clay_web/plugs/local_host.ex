defmodule ClayWeb.Plugs.LocalHost do
  @moduledoc """
  Clay Local signs every request in as its owner, so it answers only requests
  addressed to a loopback name. A DNS-rebound page reaches the same socket but
  sends its own name in `Host`, and gets a 403 here.
  """

  @behaviour Plug
  import Plug.Conn

  @loopback ["127.0.0.1", "localhost", "::1"]

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if Clay.Local.enabled?() and not loopback?(conn.host) do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(403, "Forbidden Host")
      |> halt()
    else
      conn
    end
  end

  defp loopback?(host) do
    name = host |> String.trim_leading("[") |> String.trim_trailing("]") |> String.downcase()
    name in @loopback
  end
end
