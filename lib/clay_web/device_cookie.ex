defmodule ClayWeb.DeviceCookie do
  @moduledoc """
  A first-party, signed, random browser ID used only as a trial abuse signal. It
  is set when someone asks for a trial, survives logout, and carries nothing
  about the device itself. Clay stores only a keyed hash of it on the trial. It
  lasts as long as the window in which that hash can match.
  """
  import Plug.Conn

  @cookie "_clay_device"

  @doc "Returns the browser's device ID, issuing one when it has none or a forged one."
  def fetch(conn) do
    conn = fetch_cookies(conn, signed: [@cookie])

    case conn.cookies[@cookie] do
      <<_::binary-size(22)>> = id ->
        {conn, id}

      _ ->
        id = 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
        {put_resp_cookie(conn, @cookie, id, options()), id}
    end
  end

  defp options do
    max_age = Clay.Billing.Trials.terms()["device_window_days"] * 86_400
    [sign: true, max_age: max_age, http_only: true, same_site: "Lax"]
  end
end
