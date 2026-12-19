defmodule ClayWeb.UserLive.ConfirmationTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures

  test "opening the link doesn't consume it; submitting confirms and signs in", %{conn: conn} do
    user = unconfirmed_user_fixture()
    {token, _} = generate_user_magic_link_token(user)

    document =
      conn |> get(~p"/users/log-in/#{token}") |> html_response(200) |> LazyHTML.from_document()

    assert Enum.count(LazyHTML.query(document, "#confirmation_form")) == 1
    assert Clay.Accounts.get_user_by_magic_link_token(token)
    {:ok, view, _} = live(conn, ~p"/users/log-in/#{token}")
    assert has_element?(view, "#confirmation_form")
    assert has_element?(view, "#remember-me:not([checked])")
    assert Clay.Accounts.get_user_by_magic_link_token(token)

    view
    |> form("#confirmation_form", user: %{token: token, remember_me: "false"})
    |> render_submit()

    result = follow_trigger_action(form(view, "#confirmation_form"), conn)
    assert redirected_to(result) == ~p"/"
    assert get_session(result, :user_token)
    assert Clay.Accounts.get_user!(user.id).confirmed_at
    refute Clay.Accounts.get_user_by_magic_link_token(token)
  end

  test "invalid links return to sign-in", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/users/log-in"}}} =
             live(conn, ~p"/users/log-in/invalid")
  end
end
