defmodule ClayWeb.Plugs.Parsers do
  @moduledoc """
  Wraps `Plug.Parsers` with runtime-selected body limits: hosted Clay keeps the
  8 MB ceiling, while owner-local mode allows large uploads on non-LiveView routes.
  """

  @behaviour Plug

  @impl Plug
  def init(opts) do
    %{
      hosted: Plug.Parsers.init(Keyword.put(opts, :length, Clay.Uploads.hosted_parser_length())),
      local: Plug.Parsers.init(Keyword.put(opts, :length, Clay.Uploads.local_parser_length()))
    }
  end

  @impl Plug
  def call(conn, %{hosted: hosted, local: local}) do
    if Clay.Hosted.enabled?() do
      Plug.Parsers.call(conn, hosted)
    else
      Plug.Parsers.call(conn, local)
    end
  end
end
