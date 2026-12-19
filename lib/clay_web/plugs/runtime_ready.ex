defmodule ClayWeb.Plugs.RuntimeReady do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    public? =
      conn.path_info == ["health"] or
        (Keyword.get(opts, :public_static, true) and
           List.first(conn.path_info) in ClayWeb.static_paths())

    if Clay.RuntimeRecovery.pending?() and not public? do
      conn =
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("retry-after", "5")

      if Keyword.get(opts, :page, true) and conn.method in ["GET", "HEAD"] do
        document =
          ClayWeb.Layouts.root(%{
            __changed__: nil,
            page_title: "Starting",
            inner_content: ClayWeb.Layouts.starting(%{__changed__: nil})
          })
          |> Phoenix.HTML.Safe.to_iodata()
          |> IO.iodata_to_binary()

        conn
        |> put_resp_header("refresh", "5")
        |> put_resp_content_type("text/html")
        |> send_resp(503, document)
        |> halt()
      else
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(503, "Clay is starting. Please try again shortly.")
        |> halt()
      end
    else
      conn
    end
  end
end
