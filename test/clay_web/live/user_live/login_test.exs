defmodule ClayWeb.UserLive.LoginTest do
  # shared: application config hosted and TurnstileFixtures are global
  use ClayWeb.ConnCase, async: false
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

  describe "an address held at its sign-in email quota" do
    setup do
      previous_hosted = Application.fetch_env(:clay, :hosted)
      Application.put_env(:clay, :hosted, true)
      on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous_hosted}]) end)
      Clay.TurnstileFixtures.setup_turnstile()
      user = user_fixture()
      assert_email_sent(to: user.email)
      # An attacker spends the whole hourly and daily quota from elsewhere.
      for _ <- 1..20, do: Clay.Admission.check_login_email(user, {203, 0, 113, 9}, nil)
      %{user: user}
    end

    test "reads as sent but gets no email without a human check", %{conn: conn, user: user} do
      {:ok, view, _} = live(conn, ~p"/users/log-in")
      view |> form("#login_form_magic", user: %{email: user.email}) |> render_submit()
      assert has_element?(view, "#email-sent")
      refute has_element?(view, "#flash-error")
      assert_no_email_sent()
    end

    test "still sends the owner a link once they pass the human check", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _} = live(conn, ~p"/users/log-in")
      assert has_element?(view, "#login-turnstile[data-action=login]")

      view
      |> form("#login_form_magic", user: %{email: user.email})
      |> render_submit(%{"cf-turnstile-response" => "XXXX.DUMMY.TOKEN.XXXX"})

      assert has_element?(view, "#email-sent")
      assert_email_sent(to: user.email)
    end
  end

  test "malformed email remains on the form with a recovery error", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/users/log-in")
    view |> form("#login_form_magic", user: %{email: "bad address"}) |> render_submit()
    assert has_element?(view, "#login-email[aria-invalid=true]")
    refute has_element?(view, "#email-sent")
  end
end
