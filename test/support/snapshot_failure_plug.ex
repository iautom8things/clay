defmodule Clay.SnapshotFailurePlug do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(parent), do: parent

  @impl Plug
  def call(conn, parent) do
    if conn.method == "PUT" do
      send(parent, :snapshot_put_failed)
      Plug.Conn.send_resp(conn, 503, "unknown write outcome")
    else
      Plug.Conn.send_resp(conn, 404, "not found")
    end
  end
end
