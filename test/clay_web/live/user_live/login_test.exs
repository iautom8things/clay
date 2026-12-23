defmodule ClayWeb.UserLive.LoginTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures
  import Swoosh.TestAssertions

  test "renders the login form before connecting", %{conn: conn} do
    html = conn |> get(~p"/users/log-in") |> html_response(200)
    assert html |> LazyHTML.from_document() |> LazyHTML.query("#login_form_magic") |> Enum.any?()
  end

  test "registered and unknown emails have the same visible response", %{conn: conn} do
    user = user_fixture()

    for email <- [user.email, unique_user_email()] do
      {:ok, view, _} = live(conn, ~p"/users/log-in")
      view |> form("#login_form_magic", user: %{email: email}) |> render_submit()
      assert has_element?(view, "#email-sent")
      refute has_element?(view, "#login_form_magic")
      view |> element("#login-again") |> render_click()
      assert has_element?(view, "#login_form_magic")
    end

    assert_email_sent(fn mail -> assert mail.to == [{"", user.email}] end)
  end

  test "malformed email remains on the form with a recovery error", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/users/log-in")
    view |> form("#login_form_magic", user: %{email: "bad address"}) |> render_submit()
    assert has_element?(view, "#login-email[aria-invalid=true]")
    refute has_element?(view, "#email-sent")
  end
end
