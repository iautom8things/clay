defmodule ClayWeb.LocalOwnerTest do
  # Flips application env, so it can't run beside other tests.
  # shared: application config hosted, local_owner is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner

  alias Clay.Accounts
  alias ClayWeb.UserAuth

  setup %{conn: conn} do
    on_exit(fn ->
      Application.delete_env(:clay, :local_owner)
      Application.put_env(:clay, :hosted, false)
    end)

    conn =
      conn
      |> Map.replace!(:secret_key_base, ClayWeb.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})

    %{conn: conn}
  end

  test "local Clay signs in as the admin owner without asking", %{conn: conn} do
    Application.put_env(:clay, :local_owner, true)

    conn = UserAuth.fetch_current_scope_for_user(conn, [])

    assert %{email: "owner@clay.local", role: :admin} = conn.assigns.current_scope.user
    assert {_user, _} = Accounts.get_user_by_session_token(get_session(conn, :user_token))
    assert Accounts.local_owner!().id == conn.assigns.current_scope.user.id
  end

  test "hosted Clay never signs anyone in automatically", %{conn: conn} do
    Application.put_env(:clay, :local_owner, true)
    Application.put_env(:clay, :hosted, true)

    conn = UserAuth.fetch_current_scope_for_user(conn, [])

    refute conn.assigns.current_scope
    refute get_session(conn, :user_token)
  end

  test "without the flag, an anonymous visitor stays anonymous", %{conn: conn} do
    conn = UserAuth.fetch_current_scope_for_user(conn, [])

    refute conn.assigns.current_scope
  end
end
