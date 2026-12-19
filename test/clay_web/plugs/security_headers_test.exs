defmodule ClayWeb.Plugs.SecurityHeadersTest do
  # shared: application config download_origin, upload_s3 is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  alias ClayWeb.Plugs.SecurityHeaders

  test "app pages may load images and data only from Clay", %{conn: conn} do
    [csp] = conn |> get(~p"/design") |> get_resp_header("content-security-policy")
    directives = directives(csp)

    assert directives["img-src"] == ~w('self' data: blob:)

    assert directives["connect-src"] ==
             ~w('self' data: blob: https://challenges.cloudflare.com)

    assert directives["base-uri"] == ~w('self')
    assert directives["frame-ancestors"] == ~w('self')
    assert directives["object-src"] == ~w('none')
  end

  test "the download origin is the one other image and data source" do
    previous = Application.get_env(:clay, :download_origin)
    Application.put_env(:clay, :download_origin, "https://dl.clay.test")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:clay, :download_origin, previous),
        else: Application.delete_env(:clay, :download_origin)
    end)

    directives = directives(SecurityHeaders.policy(:app))

    assert "https://dl.clay.test" in directives["img-src"]
    assert "https://dl.clay.test" in directives["connect-src"]
  end

  test "hosted uploads may POST to the upload bucket but not load images from it" do
    previous = Application.fetch_env(:clay, :upload_s3)

    Application.put_env(:clay, :upload_s3, %{
      bucket: "clay-uploads",
      region: "us-east-1",
      access_key_id: "test",
      secret_access_key: "test"
    })

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :upload_s3, value)
        :error -> Application.delete_env(:clay, :upload_s3)
      end
    end)

    directives = directives(SecurityHeaders.policy(:app))
    origin = "https://clay-uploads.s3.us-east-1.amazonaws.com"

    assert origin in directives["connect-src"]
    refute origin in directives["img-src"]
  end

  defp directives(csp) do
    for directive <- String.split(csp, ";", trim: true), into: %{} do
      [name | sources] = String.split(directive)
      {name, sources}
    end
  end
end
