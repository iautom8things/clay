defmodule ClayWeb.PageLoadsController do
  @moduledoc """
  Where a project page or the projects page goes when its account already
  has as many page loads running and waiting as `ClayWeb.PageLoads` allows.
  It holds no socket and reads no project, and answers 503 with a
  Retry-After.
  """
  use ClayWeb, :controller

  alias ClayWeb.{OpenPages, PageLoads}

  @retry_after 5

  def show(conn, params) do
    conn
    |> put_status(:service_unavailable)
    |> put_resp_header("retry-after", Integer.to_string(@retry_after))
    |> render(:show,
      page_title: "Too many pages loading",
      return_to: OpenPages.return_path(params["return_to"]),
      max: PageLoads.max()
    )
  end
end
