defmodule ClayWeb.HealthTest do
  # shared: application config role is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner

  test "health bypasses browser authentication and reports database readiness", %{conn: conn} do
    conn = get(conn, "/health")
    assert response(conn, 200) == "ok"
  end

  test "health supports HEAD", %{conn: conn} do
    conn = head(conn, "/health")
    assert conn.status == 200
  end

  test "health fails closed when the role's database is not running" do
    previous = Application.fetch_env(:clay, :role)
    Application.put_env(:clay, :role, :gateway)

    on_exit(fn ->
      case previous do
        {:ok, role} -> Application.put_env(:clay, :role, role)
        :error -> Application.delete_env(:clay, :role)
      end
    end)

    conn = ClayWeb.Plugs.Health.call(Plug.Test.conn(:get, "/health"), [])
    assert conn.status == 503
    assert conn.resp_body == "unavailable"
    assert conn.halted
  end
end
