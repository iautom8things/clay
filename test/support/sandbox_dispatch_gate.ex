defmodule Clay.SandboxDispatchGate do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(options), do: options

  @impl Plug
  def call(conn, {state, owner, phase}) do
    dispatch? =
      conn.request_path == "/containers/create" or
        String.ends_with?(conn.request_path, "/start")

    conn =
      cond do
        dispatch? and phase == :request ->
          hold(owner, conn)

        String.ends_with?(conn.request_path, "/start") and phase == :reply ->
          Plug.Conn.register_before_send(conn, &hold(owner, &1))

        true ->
          conn
      end

    Clay.SandboxAPI.call(conn, state)
  end

  defp hold(owner, conn) do
    send(owner, {:dispatch_held, conn.request_path, self()})
    receive do: (:continue -> conn)
  end
end
