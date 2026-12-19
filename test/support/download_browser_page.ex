defmodule Clay.DownloadBrowserPage do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{request_path: "/browser-fetch-proof"} = conn, _opts) do
    conn
    |> Plug.Conn.put_resp_content_type("text/html")
    |> Plug.Conn.send_resp(200, "<p id=\"viewer\">Viewer</p>")
  end

  def call(conn, session_token) do
    conn
    |> Plug.Test.init_test_session(%{user_token: session_token})
    |> ClayWeb.Endpoint.call(ClayWeb.Endpoint.init([]))
  end
end
