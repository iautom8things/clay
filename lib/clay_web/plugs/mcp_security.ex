defmodule ClayWeb.Plugs.MCPSecurity do
  @moduledoc "Validates MCP request headers before the endpoint reads the body."

  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: [segment | _]} = conn, _opts) do
    if URI.decode(segment) == "mcp", do: validate(conn), else: conn
  end

  def call(conn, _opts), do: conn

  defp validate(conn) do
    cond do
      not allowed_host?(conn) ->
        reject(conn, 403, "Forbidden Host")

      not allowed_origin?(conn) ->
        reject(conn, 403, "Forbidden Origin")

      not authenticated?(conn) ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> reject(401, "Bearer token required")

      true ->
        conn
    end
    |> authorize_actor()
  end

  defp allowed_host?(conn) do
    hosts =
      :clay
      |> Application.get_env(:mcp_hosts, local_hosts())
      |> Enum.map(&authority(&1, conn.scheme))

    host = conn.host |> String.trim_leading("[") |> String.trim_trailing("]")
    received = {String.downcase(host), conn.port}

    case get_req_header(conn, "host") do
      [] -> received in hosts
      [host] -> authority(host, conn.scheme) == received and received in hosts
      _ -> false
    end
  end

  defp authority(value, scheme) do
    case URI.new("#{scheme}://#{value}") do
      {:ok, %URI{host: host, port: port, userinfo: nil, path: nil, query: nil, fragment: nil}}
      when is_binary(host) and is_integer(port) ->
        {String.downcase(host), port}

      _ ->
        nil
    end
  end

  defp local_hosts do
    port = ClayWeb.Endpoint.config(:http)[:port] || 4747

    Enum.map(["localhost", "127.0.0.1", "[::1]"], fn host ->
      if port == 80, do: host, else: "#{host}:#{port}"
    end)
  end

  defp allowed_origin?(conn) do
    origins = Application.get_env(:clay, :mcp_origins, Enum.map(local_hosts(), &"http://#{&1}"))

    case get_req_header(conn, "origin") do
      [] -> true
      [origin] -> origin in origins
      _ -> false
    end
  end

  defp authenticated?(conn) do
    if Clay.Hosted.enabled?() do
      match?({:ok, _}, capability(conn))
    else
      match?({:ok, _}, local_actor(conn))
    end
  end

  defp authorize_actor(%{halted: true} = conn), do: conn

  defp authorize_actor(conn) do
    if Clay.Hosted.enabled?() do
      case capability(conn) do
        {:ok, session} -> assign(conn, :mcp_actor, session)
        _ -> reject(conn, 401, "Invalid session capability")
      end
    else
      case local_actor(conn) do
        {:ok, actor} -> assign(conn, :mcp_actor, actor)
        _ -> reject(conn, 401, "Invalid local credential")
      end
    end
  end

  defp local_actor(conn) do
    with token when is_binary(token) and byte_size(token) > 0 <-
           Application.get_env(:clay, :mcp_token),
         ["Bearer " <> supplied] <- get_req_header(conn, "authorization") do
      if Plug.Crypto.secure_compare(token, supplied),
        do: {:ok, Clay.Projects.local_scope()},
        else: Clay.MCP.Auth.verify_project(supplied)
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp capability(conn) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, session} <- Clay.Sessions.verify(token, conn.remote_ip) do
      {:ok, session}
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp reject(conn, status, message), do: conn |> send_resp(status, message) |> halt()
end
