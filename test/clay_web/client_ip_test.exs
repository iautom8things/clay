defmodule ClayWeb.ClientIPTest do
  # shared: application config hosted, trusted_proxy_ips is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  alias Clay.Admission
  alias ClayWeb.ClientIP

  @tunnel {127, 0, 0, 1}

  setup do
    previous = Application.get_env(:clay, :trusted_proxy_ips)
    previous_hosted = Application.fetch_env(:clay, :hosted)
    Application.put_env(:clay, :trusted_proxy_ips, [@tunnel, {0, 0, 0, 0, 0, 0, 0, 1}])
    Application.put_env(:clay, :hosted, true)

    on_exit(fn ->
      Application.put_env(:clay, :trusted_proxy_ips, previous)
      Clay.FakeAgentCLI.restore_env([{:hosted, previous_hosted}])
    end)
  end

  test "untrusted peers cannot choose their IP using headers" do
    for header <- ["cf-connecting-ip", "x-forwarded-for"] do
      assert ClientIP.resolve({192, 0, 2, 1}, [{header, "198.51.100.1"}]) == {192, 0, 2, 1}
    end
  end

  test "the tunnel peer names the client with exactly one valid CF-Connecting-IP" do
    assert ClientIP.resolve(@tunnel, [{"cf-connecting-ip", "198.51.100.1"}]) ==
             {198, 51, 100, 1}

    assert ClientIP.resolve({0, 0, 0, 0, 0, 0, 0, 1}, [{"cf-connecting-ip", "2001:db8::1"}]) ==
             {8193, 3512, 0, 0, 0, 0, 0, 1}

    for value <- ["198.51.100.1, 192.0.2.1", "invalid", "", "1.2.3"] do
      assert ClientIP.resolve(@tunnel, [{"cf-connecting-ip", value}]) == @tunnel
    end

    assert ClientIP.resolve(@tunnel, [{"x-forwarded-for", "198.51.100.1"}]) == @tunnel
  end

  test "behind the tunnel one client exhausting sign-in leaves other clients unaffected" do
    for _ <- 1..20, do: assert(:ok = Admission.check_auth_ip({198, 51, 100, 20}))

    blocked = tunnel_conn("198.51.100.20") |> post(~p"/users/log-in", login())
    assert response(blocked, 429)

    visitor = tunnel_conn("203.0.113.7") |> post(~p"/users/log-in", login())
    assert redirected_to(visitor) == ~p"/users/log-in"
  end

  test "LiveView events carry the client IP the tunnel named on the page request" do
    for _ <- 1..20, do: assert(:ok = Admission.check_auth_ip({198, 51, 100, 21}))

    {:ok, blocked, _} = live(tunnel_conn("198.51.100.21"), ~p"/users/log-in")
    blocked |> form("#login_form_magic", user: %{email: unique_email()}) |> render_submit()
    assert has_element?(blocked, "#flash-error", "Too many attempts")

    {:ok, other, _} = live(tunnel_conn("203.0.113.8"), ~p"/users/log-in")
    other |> form("#login_form_magic", user: %{email: unique_email()}) |> render_submit()
    assert has_element?(other, "#email-sent")
  end

  test "Turnstile verifies signups against the client IP, not the tunnel" do
    Clay.TurnstileFixtures.setup_turnstile()
    parent = self()

    Req.Test.stub(Clay.Turnstile, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:remoteip, URI.decode_query(body)["remoteip"]})
      Req.Test.json(conn, %{success: false, "error-codes": ["invalid-input-response"]})
    end)

    {:ok, view, _} = live(tunnel_conn("203.0.113.9"), ~p"/users/register")

    view
    |> form("#registration_form", user: %{email: unique_email()})
    |> render_submit(%{"cf-turnstile-response" => "token"})

    assert_received {:remoteip, "203.0.113.9"}
  end

  defp tunnel_conn(client) do
    put_req_header(%{build_conn() | remote_ip: @tunnel}, "cf-connecting-ip", client)
  end

  defp login, do: %{"user" => %{"token" => "unknown"}}

  defp unique_email, do: "client-ip-#{System.unique_integer([:positive])}@example.com"
end
