defmodule ClayWeb.DatabaseConnTest do
  # shared: the ConnCase sandbox owner shared with request processes
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner

  setup :register_and_log_in_user

  test "ConnCase shares its sandbox with processes serving requests", %{conn: conn} do
    test_pid = self()

    start_supervised!(
      {Task, fn -> send(test_pid, {:database_result, Clay.Repo.query!("SELECT 42").rows}) end}
    )

    assert_receive {:database_result, [[42]]}, 1000
    assert conn |> get(~p"/") |> html_response(200)
  end
end
