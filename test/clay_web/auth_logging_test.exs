defmodule ClayWeb.AuthLoggingTest do
  # shared: the global Logger level changes during capture
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner

  import Clay.AccountsFixtures
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  setup do
    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)
  end

  for {label, prefix} <- [
        {"canonical path", "/users/log-in/"},
        {"encoded users segment", "/%75sers/log-in/"},
        {"encoded log-in segment", "/users/%6Cog-in/"},
        {"both encoded segments", "/%75sers/%6Cog-in/"},
        {"fully encoded segments", "/%75%73%65%72%73/%6c%6f%67%2d%69%6e/"}
      ] do
    test "opening and confirming a magic link with #{label} never logs its secret", %{conn: conn} do
      user = unconfirmed_user_fixture()
      {token, _} = generate_user_magic_link_token(user)

      log =
        capture_log(fn ->
          result = get(conn, unquote(prefix) <> token)
          assert result.status == 200
          assert Clay.Accounts.get_user_by_magic_link_token(token)
          {:ok, view, _} = live(result)

          view
          |> form("#confirmation_form", user: %{token: token, remember_me: "false"})
          |> render_submit()

          signed_in = follow_trigger_action(form(view, "#confirmation_form"), result)
          assert redirected_to(signed_in) == ~p"/"
          assert get_session(signed_in, :user_token)
        end)

      refute log =~ token
      assert log =~ "[REDACTED]"
      assert log =~ "request_finished"
      assert log =~ "POST"
    end
  end

  for path <- ["/users/log-in", "/%75sers/%6Cog-in"] do
    test "ordinary endpoint #{path} still logs at production info level", %{conn: conn} do
      log =
        capture_log([level: :info], fn -> assert get(conn, unquote(path)).status == 200 end)

      assert log =~ "request_finished"
      assert log =~ "GET"
      assert log =~ "status: 200"
    end
  end
end
