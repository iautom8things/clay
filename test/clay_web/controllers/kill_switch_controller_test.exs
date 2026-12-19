defmodule ClayWeb.KillSwitchControllerTest do
  # shared: killSwitch locks the shared kill_switch singleton row FOR UPDATE.
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  import Clay.AccountsFixtures
  alias Clay.{Accounts, KillSwitch}
  alias Clay.Accounts.Scope

  test "guests cannot activate, resume or inspect the kill switch", %{conn: conn} do
    assert conn |> post(~p"/admin/kill-switch") |> redirected_to() == ~p"/users/log-in"
    assert conn |> post(~p"/admin/kill-switch/resume") |> redirected_to() == ~p"/users/log-in"
    assert conn |> get(~p"/admin/kill-switch") |> redirected_to() == ~p"/users/log-in"
  end

  test "member requests cannot promote themselves to admin", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())
    assert conn |> post(~p"/admin/kill-switch", %{role: "admin"}) |> response(404) == "not found"
    assert conn |> post(~p"/admin/kill-switch/resume") |> response(404) == "not found"
    assert conn |> get(~p"/admin/kill-switch") |> response(404) == "not found"
  end

  test "the authenticated admin action closes admission and reports its stored operator", %{
    conn: conn
  } do
    {:ok, admin} = Accounts.set_user_role(user_fixture(), :admin)
    conn = log_in_user(conn, admin)
    status = conn |> get(~p"/admin/kill-switch") |> json_response(200)
    refute status["admission_disabled"]

    activated = post(conn, ~p"/admin/kill-switch", %{activated_by: Ecto.UUID.generate()})
    assert get_resp_header(activated, "cache-control") == ["no-store"]
    report = json_response(activated, 200)
    assert report["admission_disabled"]
    assert report["activated_by"] == admin.id
    assert report["pending_attempts"] == []
    assert {:ok, %{admission_disabled: true}} = KillSwitch.status(Scope.for_user(admin))

    resumed = conn |> post(~p"/admin/kill-switch/resume") |> json_response(200)
    refute resumed["admission_disabled"]
  end

  test "a GET request has no activation side effect", %{conn: conn} do
    {:ok, admin} = Accounts.set_user_role(user_fixture(), :admin)
    conn = log_in_user(conn, admin)

    assert conn
           |> get(~p"/admin/kill-switch")
           |> json_response(200)
           |> Map.fetch!("admission_disabled") == false
  end
end
