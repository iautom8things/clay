defmodule ClayWeb.Plugs.DownloadOrigin do
  @moduledoc "The download host never enters the app router or reads its cookies."
  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    conn =
      if opts[:download_only],
        do: ClayWeb.Plugs.RuntimeReady.call(conn, public_static: false, page: false),
        else: conn

    cond do
      conn.halted -> conn
      Clay.Downloads.download_host?(conn.host) -> serve(conn)
      opts[:download_only] -> conn |> secure() |> not_found()
      true -> app_request(conn)
    end
  end

  defp app_request(%{path_info: [route | _]} = conn) when route in ["download", "fetch"],
    do: not_found(conn)

  defp app_request(conn), do: conn

  defp serve(conn) do
    conn = secure(conn)

    case {conn.method, conn.path_info} do
      {"GET", ["fetch", token]} ->
        with {:ok, conn} <- cors(conn),
             {:ok, url, disposition} <- Clay.Downloads.redeem(token, :fetch) do
          conn
          |> put_resp_header("content-disposition", disposition)
          |> ClayWeb.DownloadStream.send(url)
          |> halt()
        else
          _ -> not_found(conn)
        end

      {"OPTIONS", ["fetch", _token]} ->
        with {:ok, conn} <- cors(conn),
             ["GET"] <- get_req_header(conn, "access-control-request-method") do
          conn
          |> put_resp_header("access-control-allow-methods", "GET")
          |> send_resp(204, "")
          |> halt()
        else
          _ -> not_found(conn)
        end

      {"GET", ["download", token]} ->
        case Clay.Downloads.redeem(token) do
          {:ok, url, disposition} ->
            conn
            |> put_resp_header("content-disposition", disposition)
            |> put_resp_header("location", url)
            |> send_resp(302, "")
            |> halt()

          _ ->
            not_found(conn)
        end

      _ ->
        not_found(conn)
    end
  end

  defp cors(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        {:ok, conn}

      [origin] ->
        if origin == ClayWeb.Endpoint.url() do
          {:ok,
           conn
           |> put_resp_header("access-control-allow-origin", origin)
           |> put_resp_header("vary", "Origin")}
        else
          {:error, :origin}
        end

      _ ->
        {:error, :origin}
    end
  end

  defp secure(conn) do
    conn
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header(
      "content-security-policy",
      "sandbox; default-src 'none'; frame-ancestors 'none'"
    )
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("content-disposition", "attachment")
  end

  defp not_found(conn), do: conn |> send_resp(404, "not found") |> halt()
end
