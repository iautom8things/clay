defmodule ClayWeb.LocalTime do
  @moduledoc """
  The viewer's wall clock. The browser sends its UTC offset in minutes as the
  `tz_offset` connect param (assets/js/app.js); `on_mount/4` assigns it as
  `:tz_offset`. Before the socket connects, or without the param, times use
  the server's offset, which is the viewer's own on a local Mac.

  The offset is today's, so a time on the other side of a daylight-saving
  change reads an hour off. Clay has no time zone database to do better.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, get_connect_params: 1]

  # UTC-12:00 to UTC+14:00.
  @offsets -720..840

  def on_mount(:default, _params, _session, socket),
    do: {:cont, assign(socket, :tz_offset, offset(socket))}

  @doc "The browser's offset in minutes east of UTC, or nil before it connects."
  def offset(socket) do
    with true <- connected?(socket),
         %{"tz_offset" => minutes} when is_integer(minutes) and minutes in @offsets <-
           get_connect_params(socket) do
      minutes
    else
      _ -> nil
    end
  end

  @doc "`t` on the viewer's clock: `offset` minutes east of UTC, or the server's when nil."
  def to_local(%DateTime{} = t, offset) do
    t |> DateTime.to_naive() |> NaiveDateTime.add(offset || server_offset(), :minute)
  end

  @doc "Now on the viewer's clock."
  def now(offset), do: to_local(DateTime.utc_now(), offset)

  defp server_offset do
    seconds = NaiveDateTime.diff(NaiveDateTime.local_now(), NaiveDateTime.utc_now(), :second)
    round(seconds / 60)
  end
end
