defmodule ClayWeb.KillSwitchController do
  use ClayWeb, :controller

  def activate(conn, _params),
    do: respond(conn, Clay.KillSwitch.activate(conn.assigns.current_scope))

  def resume(conn, _params), do: respond(conn, Clay.KillSwitch.resume(conn.assigns.current_scope))
  def status(conn, _params), do: respond(conn, Clay.KillSwitch.status(conn.assigns.current_scope))

  defp respond(conn, {:ok, report}) do
    status = if report.admission_disabled and report.pending_attempts != [], do: 202, else: 200
    conn |> put_resp_header("cache-control", "no-store") |> put_status(status) |> json(report)
  end

  defp respond(conn, {:error, :forbidden}), do: send_resp(conn, 403, "Forbidden")

  defp respond(conn, {:error, :tasks_pending}),
    do: send_resp(conn, 409, "Task stops remain unconfirmed")
end
