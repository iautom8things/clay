defmodule Clay.StorageRequestPlug do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(parent), do: parent

  @impl Plug
  def call(conn, parent) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    send(parent, {:storage_request, conn.method, conn.request_path, conn.req_headers, body})
    Plug.Conn.send_resp(conn, 200, "<CopyObjectResult/>")
  end
end
