defmodule ClayWeb.Plugs.Health do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: method, path_info: ["health"]} = conn, _opts)
      when method in ["GET", "HEAD"] do
    repo = if Clay.Hosted.role() == :gateway, do: Clay.Gateway.Repo, else: Clay.Repo

    status =
      if Clay.RuntimeRecovery.pending?() do
        503
      else
        try do
          case Ecto.Adapters.SQL.query(repo, "SELECT 1", [], timeout: to_timeout(second: 2)) do
            {:ok, _} -> 200
            {:error, _} -> 503
          end
        rescue
          _ -> 503
        end
      end

    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, if(status == 200, do: "ok", else: "unavailable"))
    |> halt()
  end

  def call(conn, _opts), do: conn
end
