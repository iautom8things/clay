defmodule ClayWeb.DownloadStreamTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  @moduletag capture_log: true

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: Clay.DownloadStreamFailure, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{origin: "http://127.0.0.1:#{port}"}
  end

  test "an upstream failure sends 404 without its error body", %{origin: origin} do
    conn = ClayWeb.DownloadStream.send(Plug.Test.conn(:get, "/fetch"), origin)
    assert conn.status == 404
    assert conn.resp_body == "not found"
    assert Process.get({ClayWeb.DownloadStream, :conn}) == nil
  end

  test "an interrupted upstream raises and clears the tracked connection", %{origin: origin} do
    assert_raise RuntimeError, "Download stream interrupted", fn ->
      ClayWeb.DownloadStream.send(Plug.Test.conn(:get, "/fetch"), origin <> "/partial")
    end

    assert Process.get({ClayWeb.DownloadStream, :conn}) == nil
  end

  test "a real HTTP client receives complete bytes and rejects an interrupted body", %{
    origin: origin
  } do
    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {Clay.DownloadStreamProxy, origin},
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false},
          id: :download_proxy
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    proxy = "http://127.0.0.1:#{port}"

    assert {:ok, %{status: 200, body: "complete object"}} =
             Req.get(proxy <> "/complete", retry: false)

    assert {:error, %Req.TransportError{reason: :closed}} =
             Req.get(proxy <> "/partial", retry: false)
  end
end
