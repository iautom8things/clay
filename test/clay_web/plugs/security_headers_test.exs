defmodule ClayWeb.Plugs.SecurityHeadersTest do
  use ClayWeb.ConnCase, async: true
  @moduletag area: :ui

  test "app pages may load images and data only from Clay", %{conn: conn} do
    [csp] = conn |> get(~p"/design") |> get_resp_header("content-security-policy")
    directives = directives(csp)

    assert directives["img-src"] == ~w('self' data: blob:)

    assert directives["connect-src"] == ~w('self' data: blob:)

    assert directives["base-uri"] == ~w('self')
    assert directives["frame-ancestors"] == ~w('self')
    assert directives["object-src"] == ~w('none')
  end

  defp directives(csp) do
    for directive <- String.split(csp, ";", trim: true), into: %{} do
      [name | sources] = String.split(directive)
      {name, sources}
    end
  end
end
