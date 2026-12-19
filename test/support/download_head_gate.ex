defmodule Clay.DownloadHeadGate do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(parent), do: parent

  @impl Plug
  def call(conn, parent) do
    send(parent, {:preparation_head, self()})

    receive do
      :release -> Plug.Conn.send_resp(conn, 503, "head gate")
    after
      to_timeout(second: 20) -> Plug.Conn.send_resp(conn, 503, "head gate timeout")
    end
  end
end
