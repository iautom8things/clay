defmodule ClayWeb.UserLive.EmailDeliveryTest do
  # shared: application config Clay.Mailer is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures

  setup do
    previous = Application.fetch_env!(:clay, Clay.Mailer)
    Application.put_env(:clay, Clay.Mailer, adapter: Clay.FailingMailAdapter)
    on_exit(fn -> Application.put_env(:clay, Clay.Mailer, previous) end)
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
