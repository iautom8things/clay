defmodule ClayWeb.UploadAuthorizationTest do
  # shared: application config hosted, plugins_dir, role, upload_s3 and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{Chat, Jobs, Project, Projects}
  alias Clay.Accounts.Scope
  alias Clay.Projects.Record

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, conn: conn} do
    previous =
      for key <- [:workspace, :plugins_dir, :hosted, :role, :upload_s3],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :plugins_dir, Path.expand("plugins"))
    Application.put_env(:clay, :hosted, false)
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
    now = DateTime.add(DateTime.utc_now(), -10, :second)

    {:ok, _} =
      Clay.Usage.configure_account(scope.tenant_id, :credits, now, DateTime.shift(now, month: 1))

    {:ok, _} = Clay.Usage.top_up(scope.tenant_id, :starter, "upload-authorization-fixture")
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

    %{conn: log_in_user(conn, user), project: project, scope: scope}
  end

  for {hosted, upload} <- [{false, :trace}, {true, :texture_image}] do
    test "#{if hosted, do: "hosted", else: "local"} #{upload} completion denies a changed owner",
         context do
      assert_upload_denied(context, unquote(upload), unquote(hosted))
    end
  end

  for {hosted, upload, state} <- [
        {false, :trace, :canceled},
        {true, :texture_image, :trial_ended}
      ] do
    test "#{if hosted, do: "hosted", else: "local"} #{upload} completion refuses #{state}", %{
      conn: conn,
      project: project,
      scope: scope
    } do
      Application.put_env(:clay, :hosted, unquote(hosted))
      Application.put_env(:clay, :role, :web)

      Application.put_env(:clay, :upload_s3, %{
        bucket: "clay-upload-test",
        region: "us-east-1",
        access_key_id: "test-access",
        secret_access_key: "test-secret",
        session_token: "test-session-token"
      })

      {:ok, view, _} = live(conn, "/p/#{project.id}")

      selector =
        case unquote(upload) do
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

      upload =
        file_input(view, selector, unquote(upload), [
          %{name: "photo.png", content: :binary.copy(<<0>>, 1024), type: "image/png"}
        ])

      assert is_binary(render_upload(upload, "photo.png", 50))

      # Return to Talk through browser history while the upload is in flight.
      render_patch(view, ~p"/p/#{project.id}")

      before =
        {Chat.history(project), Jobs.list(project.id), File.ls(Project.media_dir(project))}

      now = DateTime.utc_now()

      {plan, start, finish} =
        case unquote(state) do
          :canceled ->
            {:free, DateTime.add(now, -10, :second), DateTime.shift(now, month: 1)}

          :trial_ended ->
            {:trial, DateTime.add(now, -100, :second), DateTime.add(now, -10, :second)}
        end

      {:ok, _} = Clay.Usage.configure_account(scope.tenant_id, plan, start, finish)
      assert Clay.Allowance.snapshot(scope).read_only?
      assert is_binary(render_upload(upload, "photo.png", 50))

      assert has_element?(view, "#chat-panel:not(.hidden) #allowance-read-only")
      refute has_element?(view, "#texture-panel")

      assert has_element?(view, "#flash-error", "upload wasn't added")

      assert {Chat.history(project), Jobs.list(project.id), File.ls(Project.media_dir(project))} ==
               before
    end
  end

  defp assert_upload_denied(
         %{conn: conn, project: project},
         name,
         hosted
       ) do
    Application.put_env(:clay, :hosted, hosted)
    Application.put_env(:clay, :role, :web)

    Application.put_env(:clay, :upload_s3, %{
      bucket: "clay-upload-test",
      region: "us-east-1",
      access_key_id: "test-access",
      secret_access_key: "test-secret",
      session_token: "test-session-token"
    })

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
