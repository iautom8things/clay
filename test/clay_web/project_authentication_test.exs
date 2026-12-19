defmodule ClayWeb.ProjectAuthenticationTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :runner

  @tag spec: ["clay.project_access.browser_sessions"]
  test "every browser project route denies a guest before loading a project", %{conn: conn} do
    for path <- [
          "/",
          "/p/missing",
          "/p/missing?tab=objects",
          "/files/missing/model.stl",
          "/downloads/missing/model.stl",
          "/project-assets/missing/model.stl",
          "/files/missing/.clay/scene.json",
          "/plugin-files/texture/preview.png"
        ] do
      result = get(conn, path)
      assert redirected_to(result) == ~p"/users/log-in"
      assert get_session(result, :user_return_to) == path
    end
  end

  test "project MCP has no unauthenticated path", %{conn: conn} do
    for path <- ["/mcp", "/mcp/missing"], method <- [:get, :post, :delete] do
      result =
        dispatch(
          %{conn | host: "localhost", port: ClayWeb.Endpoint.config(:http)[:port]},
          ClayWeb.Endpoint,
          method,
          path,
          nil
        )

      assert result.status == 401
      assert get_resp_header(result, "www-authenticate") == ["Bearer"]
    end
  end
end
