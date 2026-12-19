defmodule ClayWeb.Plugs.Activity do
  @moduledoc """
  `GET /health/activity` tells `bin/clay update` why a restart should
  wait: one sentence per reason, or an empty body when nobody is using Clay.
  A browser counts for five minutes after its last page load, navigation or
  event (`ClayWeb.BrowserActivity`). A proposal round counts while a
  contender is queued or running. Hosted Clay doesn't answer it.
  """
  @behaviour Plug

  import Plug.Conn

  @recent_seconds 300

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: method, path_info: ["health", "activity"]} = conn, _opts)
      when method in ["GET", "HEAD"] do
    if Clay.Hosted.enabled?(), do: conn, else: answer(conn)
  end

  def call(conn, _opts), do: conn

  defp answer(conn) do
    {status, body} =
      if Clay.RuntimeRecovery.pending?() do
        {503, "unavailable"}
      else
        try do
          {200, reasons(ClayWeb.BrowserActivity.idle_seconds(), Clay.Proposals.running_rounds())}
        rescue
          _ -> {503, "unavailable"}
        end
      end

    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
    |> halt()
  end

  @doc false
  def reasons(idle_seconds, running_rounds) do
    [browser(idle_seconds), rounds(running_rounds)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(&(&1 <> "\n"))
  end

  defp browser(seconds) when is_integer(seconds) and seconds < 60,
    do: "Someone used Clay in a browser less than a minute ago."

  defp browser(seconds) when is_integer(seconds) and seconds < @recent_seconds,
    do: "Someone used Clay in a browser #{div(seconds, 60)} min ago."

  defp browser(_seconds), do: nil

  defp rounds(0), do: nil
  defp rounds(1), do: "A proposal round is running."
  defp rounds(count), do: "#{count} proposal rounds are running."
end
