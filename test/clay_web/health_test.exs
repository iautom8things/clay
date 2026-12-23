defmodule ClayWeb.HealthTest do
  # shared: Clay.RuntimeRecovery state is global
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
end
