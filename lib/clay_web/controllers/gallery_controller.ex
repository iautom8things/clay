defmodule ClayWeb.GalleryController do
  use ClayWeb, :controller

  @sessions Enum.map(ClayWeb.GalleryPages.sessions(), & &1["slug"])

  def index(conn, _params), do: page(conn, "index.html")
  def coupon(conn, _params), do: page(conn, "fit-coupon/index.html")

  def show(conn, %{"slug" => slug}) when slug in @sessions,
    do: page(conn, "#{slug}/index.html")

  def show(conn, _params), do: send_resp(conn, 404, "Walkthrough not found")

  defp page(conn, relative) do
    conn
    |> put_secure_browser_headers()
    |> put_resp_header("cache-control", "public, max-age=3600")
    |> put_resp_content_type("text/html")
    |> send_file(200, Application.app_dir(:clay, "priv/static/gallery/#{relative}"))
  end
end
