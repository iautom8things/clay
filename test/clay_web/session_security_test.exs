defmodule ClayWeb.SessionSecurityTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner

  import Clay.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Clay.Accounts

  @remember_me_cookie "_clay_web_user_remember_me"

  test "logout of an aged session revokes every reissue and notifies its connected LiveView", %{
    conn: conn
  } do
    user = user_fixture()
    signed_in = sign_in(conn, user)
    original = get_session(signed_in, :user_token)
    independent = sign_in(build_conn(), user)
    independent_token = get_session(independent, :user_token)
    {:ok, view, _} = live(signed_in, ~p"/")
    assert has_element?(view, "#signed-in-email", user.email)
    original_topic = get_session(signed_in, :live_socket_id)
    ClayWeb.Endpoint.subscribe(original_topic)
    offset_user_token(original, -10, :day)

    reissued = get(signed_in, ~p"/")
    replacement = get_session(reissued, :user_token)
    assert replacement != original
    copied = get(signed_in, ~p"/")
    copied_reissue = get_session(copied, :user_token)
    assert copied_reissue != replacement
    replacement_topic = get_session(reissued, :live_socket_id)
    copied_topic = get_session(copied, :live_socket_id)
    ClayWeb.Endpoint.subscribe(replacement_topic)
    ClayWeb.Endpoint.subscribe(copied_topic)

    signed_out = delete(reissued, ~p"/users/log-out")
    assert redirected_to(signed_out) == ~p"/users/log-in"

    for topic <- [original_topic, replacement_topic, copied_topic] do
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 1000
    end

    for token <- [original, replacement, copied_reissue] do
      refute Accounts.get_user_by_session_token(token)
      guest = build_conn() |> init_test_session(%{user_token: token}) |> get(~p"/")
      assert redirected_to(guest) == ~p"/users/log-in"
    end

    assert Accounts.get_user_by_session_token(independent_token)
    assert get(independent, ~p"/").status == 200
  end

  test "logout itself can reissue an aged token and still notify its original LiveView", %{
    conn: conn
  } do
    user = user_fixture()
    signed_in = sign_in(conn, user)
    token = get_session(signed_in, :user_token)
    {:ok, view, _} = live(signed_in, ~p"/")
    assert has_element?(view, "#signed-in-email", user.email)
    original_topic = get_session(signed_in, :live_socket_id)
    ClayWeb.Endpoint.subscribe(original_topic)
    offset_user_token(token, -10, :day)

    assert redirected_to(delete(signed_in, ~p"/users/log-out")) == ~p"/users/log-in"
    assert_receive %Phoenix.Socket.Broadcast{topic: ^original_topic, event: "disconnect"}, 1000
    refute Accounts.get_user_by_session_token(token)
  end

  test "same-user remember-me opt-out clears persistent access", %{conn: conn} do
    user = user_fixture()
    signed_in = sign_in(conn, user, "true")
    previous_cookie = signed_in.resp_cookies[@remember_me_cookie].value
    signed_in = sign_in(signed_in, user, "false")

    assert get_session(signed_in, :user_token)
    refute get_session(signed_in, :user_remember_me)
    assert signed_in.resp_cookies[@remember_me_cookie].max_age == 0
    assert get(signed_in, ~p"/").status == 200
    restarted = build_conn() |> put_req_cookie(@remember_me_cookie, previous_cookie) |> get(~p"/")
    assert redirected_to(restarted) == ~p"/users/log-in"
  end

  test "switching accounts does not inherit a remembered session", %{conn: conn} do
    user_a = user_fixture()
    user_b = user_fixture()

    for choice <- ["false", nil] do
      remembered = sign_in(conn, user_a, "true")
      previous_cookie = remembered.resp_cookies[@remember_me_cookie].value
      switched = sign_in(remembered, user_b, choice)
      refute get_session(switched, :user_remember_me)
      assert switched.resp_cookies[@remember_me_cookie].max_age == 0
      assert {found, _} = Accounts.get_user_by_session_token(get_session(switched, :user_token))
      assert found.id == user_b.id

      restarted =
        build_conn() |> put_req_cookie(@remember_me_cookie, previous_cookie) |> get(~p"/")

      assert redirected_to(restarted) == ~p"/users/log-in"
    end
  end

  defp sign_in(conn, user, remember_me \\ "false") do
    {token, _} = generate_user_magic_link_token(user)
    params = if remember_me, do: %{token: token, remember_me: remember_me}, else: %{token: token}
    post(conn, ~p"/users/log-in", user: params)
  end
end
