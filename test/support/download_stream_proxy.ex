defmodule Clay.DownloadStreamProxy do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, origin), do: ClayWeb.DownloadStream.send(conn, origin <> conn.request_path)
end
