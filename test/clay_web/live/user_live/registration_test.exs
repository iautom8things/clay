defmodule ClayWeb.UserLive.RegistrationTest do
  # shared: TurnstileFixtures changes global turnstile configuration
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures
  import Swoosh.TestAssertions

  setup do
    Clay.TurnstileFixtures.setup_turnstile()
    :ok
  end

  test "signup validates email and sends a confirmation without logging in", %{conn: conn} do
    html = conn |> get(~p"/users/register") |> html_response(200)

    assert LazyHTML.from_fragment(html)
           |> LazyHTML.query("#registration_form")
           |> LazyHTML.to_tree() != []

    {:ok, view, _} = live(conn, ~p"/users/register")
    assert has_element?(view, "#registration-email[autocomplete=email]")
    view |> form("#registration_form", user: %{email: "bad address"}) |> render_change()
    assert has_element?(view, "#registration-email[aria-invalid=true]")
    email = unique_user_email()

    view
    |> form("#registration_form", user: %{email: email})
    |> render_submit(%{"cf-turnstile-response" => "XXXX.DUMMY.TOKEN.XXXX"})

    assert has_element?(view, "#email-sent")
    refute has_element?(view, "#registration_form")
    user = Clay.Accounts.get_user_by_email(email)
    assert user.tenant_id
    refute user.confirmed_at

    assert_email_sent(fn mail ->
      assert mail.to == [{"", email}]
      assert mail.subject == "Confirm your Clay account"
      assert mail.text_body =~ "/users/log-in/"
      assert mail.text_body =~ "15 minutes"
    end)

    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/")
  end

  test "duplicate signup shows a field error", %{conn: conn} do
    user = user_fixture()
    {:ok, view, _} = live(conn, ~p"/users/register")

    view
    |> form("#registration_form", user: %{email: user.email})
    |> render_submit(%{"cf-turnstile-response" => "XXXX.DUMMY.TOKEN.XXXX"})

    assert has_element?(view, "#registration-email[aria-invalid=true]")
    refute has_element?(view, "#email-sent")
  end

  test "a signed-in user returns to projects", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/users/register")
  end
end
