defmodule ClayWeb.EndpointIsolation do
  @moduledoc "Wraps Phoenix's completed endpoint call before socket dispatch."

  def before_dispatch(conn) do
    download? = Clay.Downloads.download_host?(conn.host)

    conn =
      if Clay.RuntimeRecovery.pending?() and not download?,
        do: ClayWeb.Plugs.LocalHost.call(conn, []),
        else: conn

    opts = if download?, do: [public_static: false, page: false], else: []
    conn = if conn.halted, do: conn, else: ClayWeb.Plugs.RuntimeReady.call(conn, opts)
    {conn, download?}
  end

  defmacro __before_compile__(_env) do
    quote do
      defoverridable call: 2

      @impl Plug
      def call(conn, opts) do
        {conn, download?} = ClayWeb.EndpointIsolation.before_dispatch(conn)

        cond do
          conn.halted -> conn
          download? -> ClayWeb.DownloadEndpoint.call(conn, [])
          true -> super(conn, opts)
        end
      end
    end
  end
end
