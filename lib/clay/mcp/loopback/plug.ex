defmodule Clay.MCP.Loopback.Plug do
  @moduledoc """
  The loopback's HTTP side (`Clay.MCP.Loopback`): `POST /mcp/<project key>`
  with one JSON-RPC message of at most 4 MiB, answered by `Clay.MCP.Server`
  with the worker's profile. GET and DELETE get 405, any other path 404.

  Before the body is read, the Host header must be exactly
  `127.0.0.1:<port>`, there must be no Origin header, and the bearer token
  must be the session capability. These keep out other local clients and
  browsers; the agent's own shell runs as the same user and can read the
  capability, and so reaches the same tools Codex offers it.

  MCP 2025-06-18 has no batches, and Codex sends none: a JSON array gets
  -32600.
  """

  @behaviour Plug

  import Plug.Conn

  alias Clay.MCP.{Loopback, Server}

  @max_body 4 * 1024 * 1024

  @impl Plug
  def init(server), do: server

  @impl Plug
  def call(conn, server) do
    settings = Loopback.settings(server)

    with :ok <- route(conn, settings.key),
         :ok <- local(conn, settings.port),
         :ok <- bearer(conn, settings.capability),
         {:ok, body, conn} <- read(conn) do
      respond(conn, Jason.decode(body), fn name, args ->
        Loopback.call(server, settings.key, name, args)
      end)
    else
      {:refuse, status} -> send_resp(conn, status, "")
    end
  end

  defp route(%{path_info: ["mcp", key], method: "POST"}, key), do: :ok
  defp route(%{path_info: ["mcp", key]}, key), do: {:refuse, 405}
  defp route(_conn, _key), do: {:refuse, 404}

  defp local(conn, port) do
    if get_req_header(conn, "host") == ["127.0.0.1:#{port}"] and
         get_req_header(conn, "origin") == [],
       do: :ok,
       else: {:refuse, 403}
  end

  defp bearer(conn, capability) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         true <- Plug.Crypto.secure_compare(token, capability) do
      :ok
    else
      _ -> {:refuse, 401}
    end
  end

  defp read(conn) do
    with [length] <- get_req_header(conn, "content-length"),
         {length, ""} when length > @max_body <- Integer.parse(length) do
      {:refuse, 413}
    else
      _ ->
        case read_body(conn, length: @max_body) do
          {:ok, body, conn} -> {:ok, body, conn}
          {:more, _partial, _conn} -> {:refuse, 413}
          {:error, _reason} -> {:refuse, 400}
        end
    end
  end

  defp respond(conn, {:ok, %{} = message}, call) do
    case Server.rpc(message, :worker, call) do
      nil -> send_resp(conn, 202, "")
      reply -> json(conn, 200, reply)
    end
  end

  defp respond(conn, {:ok, list}, _call) when is_list(list),
    do: json(conn, 400, Server.error(-32600, "Batches are not supported"))

  defp respond(conn, {:ok, _other}, _call),
    do: json(conn, 400, Server.error(-32600, "Invalid request"))

  defp respond(conn, {:error, _}, _call),
    do: json(conn, 400, Server.error(-32700, "Parse error"))

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode_to_iodata!(body))
  end
end
