defmodule Clay.VersionStoragePlug do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(options), do: options

  @impl Plug
  def call(conn, {parent, responses}) do
    conn = fetch_query_params(conn)

    send(
      parent,
      {:version_request, conn.method, conn.request_path, conn.query_params, conn.req_headers}
    )

    response =
      Agent.get_and_update(responses, fn [response | remaining] -> {response, remaining} end)

    case response do
      {status, body} ->
        send_resp(conn, status, body)

      {status, headers, body} ->
        conn
        |> merge_resp_headers(headers)
        |> send_resp(status, body)
    end
  end
end
