defmodule ClayWeb.ReelController do
  use ClayWeb, :controller
  alias Clay.Studio.Reel

  def index(conn, _params), do: respond(conn, Reel.index(conn.assigns.authorized_project))

  def turn(conn, %{"turn" => turn} = params) do
    with {seq, ""} when seq >= 0 <- Integer.parse(params["after"] || "0") do
      respond(conn, Reel.turn(conn.assigns.authorized_project, turn, seq))
    else
      _ -> respond(conn, {:error, :unavailable})
    end
  end

  def frame(conn, %{"turn" => turn, "seq" => seq}) do
    with {seq, ""} when seq > 0 <- Integer.parse(seq) do
      respond(conn, Reel.frame(conn.assigns.authorized_project, turn, seq))
    else
      _ -> respond(conn, {:error, :unavailable})
    end
  end

  defp respond(conn, result) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case result do
      {:ok, value} -> json(conn, value)
      _ -> conn |> put_status(404) |> json(%{available: false, reason: "Replay is unavailable."})
    end
  end
end
