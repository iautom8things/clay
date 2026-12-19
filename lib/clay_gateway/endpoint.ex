defmodule ClayGateway.Endpoint do
  use Phoenix.Endpoint, otp_app: :clay

  socket "/runner", ClayGateway.RunnerSocket,
    websocket: [
      connect_info: [:peer_data],
      max_frame_size: 131_072,
      compress: false
    ],
    longpoll: false

  plug Clay.Gateway.Deploy
  plug :check_drain
  plug ClayWeb.Plugs.Health
  plug ClayGateway.Bootstrap
  plug ClayGateway.Responses
  plug :not_found

  # The guard runs ahead of the socket dispatch that Phoenix puts before every plug.
  @impl Plug
  def call(conn, opts) do
    case ClayGateway.BodyGuard.call(conn, []) do
      %{halted: true} = conn -> conn
      conn -> super(conn, opts)
    end
  end

  defp not_found(conn, _opts), do: Plug.Conn.send_resp(conn, 404, "not found")

  defp check_drain(conn, _opts) do
    if Clay.Gateway.Streams.accepting?() do
      conn
    else
      conn |> Plug.Conn.send_resp(503, "draining") |> Plug.Conn.halt()
    end
  end
end
