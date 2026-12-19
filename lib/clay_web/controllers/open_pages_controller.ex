defmodule ClayWeb.OpenPagesController do
  @moduledoc """
  Where a signed-in page goes when its account already has as many pages
  open as `ClayWeb.OpenPages` allows, and where a page it closed goes. It
  holds no socket. "Open here" closes the oldest page and opens this one.
  """
  use ClayWeb, :controller

  alias ClayWeb.OpenPages

  def show(conn, params) do
    closed? = params["closed"] == "true"

    render(conn, :show,
      page_title: if(closed?, do: "This page closed", else: "Too many pages open"),
      return_to: OpenPages.return_path(params["return_to"]),
      closed?: closed?,
      max: OpenPages.max()
    )
  end

  def open(conn, params) do
    :ok = OpenPages.make_room(conn.assigns.current_scope.tenant_id)
    redirect(conn, to: OpenPages.return_path(params["return_to"]))
  end
end
