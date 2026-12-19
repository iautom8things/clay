defmodule ClayWeb.UserLive.EmailDeliveryTest do
  # shared: application config Clay.Mailer is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures

  setup do
    Clay.TurnstileFixtures.setup_turnstile()
    previous = Application.fetch_env!(:clay, Clay.Mailer)
    Application.put_env(:clay, Clay.Mailer, adapter: Clay.FailingMailAdapter)
    on_exit(fn -> Application.put_env(:clay, Clay.Mailer, previous) end)
  end

  test "signup delivery failure keeps the account and offers another sign-in attempt", %{
    conn: conn
  } do
    email = unique_user_email()
    {:ok, view, _} = live(conn, ~p"/users/register")

    assert {:error, {:live_redirect, %{to: "/users/log-in"}}} =
             view
             |> form("#registration_form", user: %{email: email})
             |> render_submit(%{"cf-turnstile-response" => "XXXX.DUMMY.TOKEN.XXXX"})

    assert user = Clay.Accounts.get_user_by_email(email)
    assert user.tenant_id
    refute Clay.Repo.get_by(Clay.Accounts.UserToken, user_id: user.id)
  end

  test "a failed sign-in email leaves the form available to retry", %{conn: conn} do
    user = unconfirmed_user_fixture()
    {:ok, view, _} = live(conn, ~p"/users/log-in")
    view |> form("#login_form_magic", user: %{email: user.email}) |> render_submit()
    assert has_element?(view, "#login_form_magic")
    assert has_element?(view, "#flash-error")
    refute has_element?(view, "#email-sent")
    refute Clay.Repo.get_by(Clay.Accounts.UserToken, user_id: user.id)
  end
end
