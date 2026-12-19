defmodule ClayWeb.Plugs.HostedRoutes do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if Clay.Hosted.enabled?() and dev_route?(Enum.map(conn.path_info, &URI.decode/1)) do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(404, Clay.Hosted.message())
      |> halt()
    else
      conn
    end
  end

  def on_mount(:default, _params, _session, socket) do
    case Clay.Hosted.local_only() do
      :ok ->
        {:cont, socket}

      {:error, message} ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, message)
         |> Phoenix.LiveView.redirect(to: "/")}
    end
  end

  defp dev_route?(["design" | _]), do: true
  defp dev_route?(["dev" | _]), do: true
  defp dev_route?(["phoenix", "live_reload" | _]), do: true
  defp dev_route?(_), do: false
end
