defmodule Clay.DownloadStreamFailure do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{request_path: "/complete"} = conn, _opts),
    do: Plug.Conn.send_resp(conn, 200, "complete object")

  def call(%{request_path: "/partial"} = conn, _opts) do
    conn = Plug.Conn.send_chunked(conn, 200)
    {:ok, _} = Plug.Conn.chunk(conn, "partial object")
    raise "Upstream interrupted"
  end

  def call(conn, _opts), do: Plug.Conn.send_resp(conn, 503, "unavailable")
end
