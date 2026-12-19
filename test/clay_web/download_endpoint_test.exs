defmodule ClayWeb.DownloadEndpointTest do
  # shared: application config download_origin is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :storage

  setup do
    previous = Application.fetch_env(:clay, :download_origin)
    Application.put_env(:clay, :download_origin, "https://DOWNLOAD.CLAY.TEST")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :download_origin, value)
        :error -> Application.delete_env(:clay, :download_origin)
      end
    end)

    :ok
  end

  test "both endpoints reject app routes and transports on case-equivalent download hosts" do
    for endpoint <- [ClayWeb.Endpoint, ClayWeb.DownloadEndpoint],
        host <- [
          "download.clay.test",
          "DOWNLOAD.CLAY.TEST",
          "Download.Clay.Test",
          "download.clay.test."
        ],
        path <- [
          "/users/log-in",
          "/assets/app.js",
          "/live/websocket?vsn=2.0.0",
          "/live/longpoll?vsn=2.0.0"
        ],
        method <- [:get, :post, :options] do
      result = dispatch(build_conn(), endpoint, method, "https://#{host}#{path}", nil)
      assert response(result, 404) == "not found"
      assert get_resp_header(result, "set-cookie") == []
      assert get_resp_header(result, "access-control-allow-origin") == []
      assert get_resp_header(result, "x-content-type-options") == ["nosniff"]

      assert get_resp_header(result, "content-security-policy") == [
               "sandbox; default-src 'none'; frame-ancestors 'none'"
             ]
    end
  end

  test "the supervised download endpoint serves a separate loopback listener with no app fallback" do
    assert List.keymember?(
             Supervisor.which_children(Clay.Supervisor),
             ClayWeb.DownloadEndpoint,
             0
           )

    assert ClayWeb.DownloadEndpoint.__sockets__() == []

    config =
      Application.fetch_env!(:clay, ClayWeb.DownloadEndpoint)
      |> Keyword.merge(otp_app: :clay, code_reloader: false, http: [ip: {127, 0, 0, 1}, port: 0])

    [spec] = Bandit.PhoenixAdapter.child_specs(ClayWeb.DownloadEndpoint, config)
    server = start_supervised!(spec)
    {:ok, {ip, port}} = ThousandIsland.listener_info(server)
    assert ip == {127, 0, 0, 1}

    for host <- ["DOWNLOAD.CLAY.TEST", "app.clay.test"],
        path <- ["/users/log-in", "/live/websocket?vsn=2.0.0", "/live/longpoll?vsn=2.0.0"] do
      response =
        Req.request!(
          method: :options,
          url: "http://127.0.0.1:#{port}#{path}",
          headers: [{"host", host}],
          redirect: false
        )

      assert response.status == 404
      assert Req.Response.get_header(response, "set-cookie") == []
      assert Req.Response.get_header(response, "access-control-allow-origin") == []
    end
  end
end
