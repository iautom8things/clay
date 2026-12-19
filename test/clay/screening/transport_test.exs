defmodule Clay.Screening.TransportTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent
  import ExUnit.CaptureLog
  alias Clay.Screening.{Jev, Moderation}
  alias Clay.ScreeningFakes, as: Fake

  test "both clients succeed through the real HTTP adapter" do
    parent = self()

    url =
      serve(fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(parent, {:request, conn.request_path, conn.req_headers, Jason.decode!(raw)})
        body = if conn.request_path == "/jev", do: Fake.jev(), else: Fake.moderation()

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end)

    assert {:ok, %{scores: scores}} =
             Jev.screen("safe holder", options(url <> "/jev"))

    assert map_size(scores) == 6
    assert_receive {:request, "/jev", headers, %{"state" => %{"message" => "safe holder"}}}
    assert {"authorization", "Bearer fake-key"} in headers

    assert {:ok, %{flagged: false}} =
             Moderation.screen("safe holder", [], options(url <> "/moderation"))

    assert_receive {:request, "/moderation", headers, %{"model" => "omni-moderation-2024-09-26"}}
    assert {"authorization", "Bearer fake-key"} in headers
  end

  test "malformed JSON from a real endpoint fails without logging the response or credentials" do
    secret = "private malformed response"

    url =
      serve(fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"echo":"#{secret}",))
      end)

    log =
      capture_log(fn ->
        assert {:error, :unavailable} = Jev.screen(secret, options(url))

        assert {:error, :unavailable} =
                 Moderation.screen(secret, [], options(url))
      end)

    refute log =~ secret
    refute log =~ "fake-key"
  end

  test "redirects with a reachable destination never forward either sensitive request" do
    parent = self()

    destination =
      serve(fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:destination, conn.req_headers, body})
        Plug.Conn.send_resp(conn, 200, "should not be contacted")
      end)

    source =
      serve(fn conn ->
        send(parent, :source_contacted)

        conn
        |> Plug.Conn.put_resp_header("location", destination <> "/leak")
        |> Plug.Conn.send_resp(302, "")
      end)

    assert {:error, {:http, 302}} = Jev.screen("private text", options(source))
    assert_receive :source_contacted
    refute_received {:destination, _, _}

    assert {:error, {:http, 302}} =
             Moderation.screen("private text", [], options(source))

    assert_receive :source_contacted
    refute_received {:destination, _, _}
  end

  defp options(url),
    do: [url: url, api_key: "fake-key", timeout: to_timeout(second: 30)]

  defp serve(handler) do
    listener =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: {Fake, handler}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: make_ref()
        )
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    "http://127.0.0.1:#{port}"
  end
end
