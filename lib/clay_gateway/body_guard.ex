defmodule ClayGateway.BodyGuard do
  @moduledoc """
  Keeps request bodies the gateway does not read out of memory.

  Before parsing the next request on a kept-alive HTTP/1 connection, Bandit
  reads up to 8 MB of whatever body the last response left unread, outside the
  body budget and with no capability checked. Only `POST /v1/responses` reads a
  body, so any other request that declares one is refused before anything reads
  it, and every response that leaves a body unread closes the connection.
  HTTP/2 resets such a stream instead of reading it, and forbids the header.
  """
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    cond do
      not body?(conn) ->
        conn

      conn.method == "POST" and conn.request_path == "/v1/responses" ->
        register_before_send(conn, &close_unread/1)

      true ->
        conn
        |> close()
        |> put_resp_content_type("application/json")
        |> send_resp(413, ~s({"error":"body_not_accepted"}))
        |> halt()
    end
  end

  @doc "Marks the request body as read to its end, so the connection may carry another request."
  def read(conn), do: put_private(conn, :gateway_body_read, true)

  defp body?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      get_req_header(conn, "content-length") not in [[], ["0"]]
  end

  defp close_unread(%{private: %{gateway_body_read: true}} = conn), do: conn
  defp close_unread(conn), do: close(conn)

  defp close(conn) do
    if get_http_protocol(conn) == :"HTTP/2",
      do: conn,
      else: put_resp_header(conn, "connection", "close")
  end
end
