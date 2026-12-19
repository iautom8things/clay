defmodule ClayWeb.OAuthDiscoveryTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner
  @moduletag :no_sandbox

  @moduletag spec: "agents.antigravity.discovery"

  test "OAuth discovery paths return JSON 404 without raising" do
    for name <- ~w(oauth-protected-resource oauth-authorization-server openid-configuration),
        suffix <- ["", "/", "/mcp/project"] do
      conn = get(build_conn(), "/.well-known/#{name}#{suffix}")
      assert json_response(conn, 404) == %{"error" => "not_found"}
    end
  end

  test "a discovery response keeps the connection open for the next POST" do
    # This checks connection reuse, so scheduling pauses must not expire the listener or reads.
    listener =
      start_supervised!(
        {Bandit,
         plug: ClayWeb.Endpoint,
         ip: {127, 0, 0, 1},
         port: 0,
         thousand_island_options: [read_timeout: :infinity]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :line])

    on_exit(fn -> :gen_tcp.close(socket) end)

    assert :ok =
             :gen_tcp.send(
               socket,
               "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: localhost\r\n\r\n"
             )

    assert {404, ~s({"error":"not_found"})} = response(socket)

    assert :ok =
             :gen_tcp.send(
               socket,
               "POST /mcp/project HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n"
             )

    assert {403, "Forbidden Host"} = response(socket)
  end

  defp response(socket) do
    assert {:ok, status_line} = :gen_tcp.recv(socket, 0, :infinity)
    [_, code | _] = String.split(status_line)
    headers = headers(socket, %{})
    :ok = :inet.setopts(socket, packet: :raw)

    assert {:ok, body} =
             :gen_tcp.recv(
               socket,
               String.to_integer(headers["content-length"]),
               :infinity
             )

    :ok = :inet.setopts(socket, packet: :line)
    {String.to_integer(code), body}
  end

  defp headers(socket, acc) do
    assert {:ok, line} = :gen_tcp.recv(socket, 0, :infinity)

    if line == "\r\n" do
      acc
    else
      [name, value] = String.split(String.trim(line), ":", parts: 2)
      headers(socket, Map.put(acc, String.downcase(name), String.trim(value)))
    end
  end
end
