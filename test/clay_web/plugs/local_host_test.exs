defmodule ClayWeb.Plugs.LocalHostTest do
  # Clay Local's owner sign-in must not reach a DNS-rebound page.
  # shared: application config local is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  alias ClayWeb.Plugs.LocalHost

  setup do
    previous = Application.fetch_env(:clay, :local)
    Application.put_env(:clay, :local, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :local, value)
        :error -> Application.delete_env(:clay, :local)
      end
    end)
  end

  test "Clay Local refuses any Host but a loopback name, before the router", %{conn: conn} do
    for path <- ["/", "/users/export", "/chatgpt/sign-in", "/files/box/box.scad"] do
      response = conn |> Map.put(:host, "evil.example") |> get(path)
      assert response.status == 403
      assert response.resp_body == "Forbidden Host"
    end
  end

  test "loopback names pass in Clay Local, and every name passes elsewhere" do
    for host <- ["127.0.0.1", "localhost", "LOCALHOST", "[::1]"] do
      refute LocalHost.call(%{build_conn() | host: host}, []).halted
    end

    assert LocalHost.call(%{build_conn() | host: "localhost.evil.example"}, []).halted

    Application.put_env(:clay, :local, false)
    refute LocalHost.call(%{build_conn() | host: "clay.example.com"}, []).halted
  end
end
