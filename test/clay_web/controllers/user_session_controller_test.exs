defmodule ClayWeb.UserSessionControllerTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner

  import Clay.AccountsFixtures
  alias Clay.Accounts

  test "an email link signs in, rotates the session, and cannot be reused", %{conn: conn} do
    user = unconfirmed_user_fixture()
    {token, _} = generate_user_magic_link_token(user)

    conn =
      conn
      |> init_test_session(to_be_removed: true)
      |> post(~p"/users/log-in", user: %{token: token})

    assert redirected_to(conn) == ~p"/"
    assert session = get_session(conn, :user_token)
    refute get_session(conn, :to_be_removed)
    assert {confirmed, _} = Accounts.get_user_by_session_token(session)
    assert confirmed.confirmed_at
    replay = post(build_conn(), ~p"/users/log-in", user: %{token: token})
    assert redirected_to(replay) == ~p"/users/log-in"
    refute get_session(replay, :user_token)
  end

  test "remember me is opt-in and sign-out revokes the token and cookies", %{conn: conn} do
    user = user_fixture()
    {token, _} = generate_user_magic_link_token(user)
    conn = post(conn, ~p"/users/log-in", user: %{token: token, remember_me: "true"})
    session = get_session(conn, :user_token)
    assert conn.resp_cookies["_clay_web_user_remember_me"].max_age == 14 * 24 * 60 * 60
    conn = delete(conn, ~p"/users/log-out")
    assert redirected_to(conn) == ~p"/users/log-in"
    refute get_session(conn, :user_token)
    refute Accounts.get_user_by_session_token(session)
    assert conn.resp_cookies["_clay_web_user_remember_me"].max_age == 0
  end

  test "sign-in returns to the project that required authentication", %{conn: conn} do
    conn = get(conn, ~p"/p/missing?tab=media")
    assert redirected_to(conn) == ~p"/users/log-in"
    user = user_fixture()
    {token, _} = generate_user_magic_link_token(user)
    conn = post(conn, ~p"/users/log-in", user: %{token: token})
    assert redirected_to(conn) == ~p"/p/missing?tab=media"
  end

  test "malformed sign-in requests recover without crashing", %{conn: conn} do
    for params <- [
          %{},
          %{"user" => %{"token" => "%%%"}},
          %{"user" => %{"token" => %{}}},
          %{"user" => %{"email" => "a@b.com", "password" => "unused"}}
        ] do
      result = post(conn, ~p"/users/log-in", params)
      assert redirected_to(result) == ~p"/users/log-in"
      refute get_session(result, :user_token)
    end
  end
end
