defmodule ClayGateway.Bootstrap do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{request_path: "/runner/bootstrap", method: "POST"} = conn, _) do
    case Clay.Gateway.BootstrapAdmission.admit(conn.remote_ip) do
      {:ok, lease} ->
        try do
          exchange(conn)
        after
          Clay.Gateway.BootstrapAdmission.release(lease)
        end

      {:error, :rate_limited} ->
        respond(conn, 429, %{error: "rate_limited"})

      _ ->
        respond(conn, 503, %{error: "bootstrap_unavailable"})
    end
  end

  def call(%{request_path: "/runner/bootstrap"} = conn, _),
    do: conn |> put_resp_header("allow", "POST") |> respond(405, %{error: "POST required"})

  def call(conn, _), do: conn

  defp exchange(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        case Clay.Sessions.Bootstrap.exchange(token, conn.remote_ip) do
          {:ok, credentials} -> respond(conn, 200, credentials)
          {:error, :unauthorized} -> respond(conn, 401, %{error: "unauthorized"})
          {:error, _} -> respond(conn, 503, %{error: "bootstrap_unavailable"})
        end

      _ ->
        respond(conn, 401, %{error: "unauthorized"})
    end
  end

  defp respond(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
