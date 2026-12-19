defmodule ClayWeb.AccountDataController do
  use ClayWeb, :controller
  alias Clay.Accounts
  alias Clay.Retention.ExportJob

  def export(conn, _params) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case ExportJob.request(conn.assigns.current_scope) do
      {:ok, {:ready, path}} ->
        send_download(conn, {:file, path},
          filename: "clay-data.zip",
          content_type: "application/zip"
        )

      {:ok, :pending} ->
        conn
        |> put_resp_header("retry-after", "30")
        |> send_resp(202, "Your data export is being prepared. Reload this page in a minute.")

      {:error, {:rate_limited, seconds} = reason} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(seconds))
        |> send_resp(429, Clay.Admission.message(reason))

      {:error, _} ->
        send_resp(conn, 503, "Your data export could not be completed. Try again.")
    end
  end

  def delete(conn, _params) do
    case Accounts.delete_account(conn.assigns.current_scope) do
      {:ok, _} ->
        conn
        |> put_flash(:info, "Account deletion requested. Access has been revoked.")
        |> ClayWeb.UserAuth.log_out_user()

      {:error, _} ->
        send_resp(conn, 503, "Account deletion could not be requested. Try again.")
    end
  end
end
