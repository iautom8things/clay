defmodule ClayWeb.UploadAuthorizationTest do
  # shared: application config plugins_dir, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{Chat, Jobs, Project, Projects}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, conn: conn} do
    previous =
      for key <- [:workspace, :plugins_dir],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :plugins_dir, Path.expand("plugins"))
    Clay.Plugins.reload()

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.Plugins.reload()
    end)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {:ok, project} = Projects.create(scope, "Uploads")

    {:ok, _object} =
      Clay.Scene.put_object(project, %{
        "id" => "part",
        "name" => "Part",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      })

    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1, objects: []})
    )

    %{conn: log_in_user(conn, user), project: project}
  end

  for upload <- [:trace, :texture_image] do
    test "#{upload} completion denies a changed owner", context do
      assert_upload_denied(context, unquote(upload))
    end
  end

  defp assert_upload_denied(%{conn: conn, project: project}, name) do
    {:ok, view, _} = live(conn, "/p/#{project.id}")
    # The mount's async work (the mat links) lands first: landing after the
    # owner changes, the authorization hook would deny it before the upload.
    render_async(view)

    selector =
      case name do
        :trace ->
          view |> element("#tab-objects") |> render_click()
          view |> element("#tab-media") |> render_click()
          view |> element("#trace-show") |> render_click()
          "#trace-upload"

        :texture_image ->
          view |> element("#tab-objects") |> render_click()
          view |> element("#row-part [phx-click=select]") |> render_click()
          view |> element("#texture-part") |> render_click()
          view |> element("#texture-categories [phx-value-category=image]") |> render_click()
          "#texture-form"
      end

    assert has_element?(view, selector)

    upload =
      file_input(view, selector, name, [
        %{name: "photo.png", content: :binary.copy(<<0>>, 1024), type: "image/png"}
      ])

    assert is_binary(render_upload(upload, "photo.png", 50))
    before = {Chat.history(project), Jobs.list(project.id), File.ls(Project.media_dir(project))}
    other = Clay.AccountsFixtures.user_fixture()

    Clay.Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Clay.Repo.update!()

    ref = Process.monitor(view.pid)

    # render_upload syncs with the test's client after the last chunk, and can
    # reach it while it exits on the view's redirect: the call then exits with
    # :noproc instead of returning the redirect. The view's own exit carries
    # the redirect either way.
    try do
      render_upload(upload, "photo.png", 50)
    catch
      :exit, _reason -> :exited
    else
      result -> assert {:error, {:redirect, %{to: "/"}}} = result
    end

    assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, {:redirect, %{to: "/"}}}}, 1000

    assert {Chat.history(project), Jobs.list(project.id), File.ls(Project.media_dir(project))} ==
             before
  end
end
