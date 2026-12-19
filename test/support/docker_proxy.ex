defmodule Clay.DockerProxy do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(state), do: state

  @impl Plug
  def call(conn, state) do
    {:ok, body, conn} = read_body(conn)
    socket = Agent.get(state, & &1.socket)

    path =
      conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

    {:ok, response} =
      Req.request(
        method: String.downcase(conn.method) |> String.to_existing_atom(),
        url: "http://localhost" <> path,
        unix_socket: socket,
        body: body,
        headers: [{"content-type", "application/json"}],
        retry: false,
        redirect: false
      )

    lost? =
      Agent.get_and_update(state, fn data ->
        lost? = data.lost_reply and String.ends_with?(conn.request_path, "/start")
        {lost?, %{data | lost_reply: data.lost_reply and not lost?, calls: [path | data.calls]}}
      end)

    if lost?,
      do: send_resp(conn, 503, "{}"),
      else:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          response.status,
          if(is_binary(response.body), do: response.body, else: Jason.encode!(response.body))
        )
  end
end
