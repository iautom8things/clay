defmodule ClayWeb.EndpointIsolation do
  @moduledoc "Wraps Phoenix's completed endpoint call, so nothing, sockets included, runs before recovery ends."

  def before_dispatch(conn) do
    conn =
      if Clay.RuntimeRecovery.pending?(),
        do: ClayWeb.Plugs.LocalHost.call(conn, []),
        else: conn

    if conn.halted, do: conn, else: ClayWeb.Plugs.RuntimeReady.call(conn, [])
  end

  defmacro __before_compile__(_env) do
    quote do
      defoverridable call: 2

      @impl Plug
      def call(conn, opts) do
        conn = ClayWeb.EndpointIsolation.before_dispatch(conn)
        if conn.halted, do: conn, else: super(conn, opts)
      end
    end
  end
end
