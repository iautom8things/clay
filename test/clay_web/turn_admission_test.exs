defmodule ClayWeb.TurnAdmissionTest do
  # shared: application config hosted, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  require Phoenix.LiveView
  import Phoenix.LiveViewTest
  import Clay.AccountsFixtures
  alias Clay.{Admission, Accounts.Scope, Chat, Projects}

  setup do
    previous = Application.fetch_env!(:clay, :workspace)
    previous_hosted = Application.fetch_env(:clay, :hosted)
    workspace = Path.join(System.tmp_dir!(), "p32-turns-#{System.unique_integer([:positive])}")
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :hosted, false)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.FakeAgentCLI.restore_env([{:hosted, previous_hosted}])
      Clay.TestTasks.settle_and_rm_rf!(workspace)
    end)

    scope = Scope.for_user(user_fixture())
    project = project_fixture(scope)
    %{project: project, scope: scope}
  end

  defp project_fixture(scope) do
    {:ok, project} =
      Projects.create(scope, "Admission fixture #{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project.dir, ".clay/out"))

    File.write!(
      Path.join(project.dir, ".clay/out/scene.json"),
      ~s({"version":1,"objects":[],"negatives":[],"collisions":[]})
    )

    start_supervised!({Clay.AgentProbe, slug: project.id, owner: self()}, id: project.id)
    project
  end

  for {event, selector, expected} <- [
        {"send", "#composer-form", "make a cube"},
        {"answer", "#open-question [phx-value-answer='Screws']", "Screws"},
        {"quick", "#quick-prompts [phx-click=quick]", "render"},
        {"guide_ask", "[phx-click=guide_ask]", "The assembly check found problems"},
        {"fit_ask", "[phx-click=fit_ask]", "The fit check found problems"},
        {"scene_fix", "#scene-fix", "Clay can't load .clay/scene.json"},
        {"upload_media", "#media-upload", "A new reference mesh is ready"}
      ] do
    test "#{event} rejects before work and its allowed counterpart reaches the agent", %{
      conn: conn,
      project: project,
      scope: scope
    } do
      event = unquote(event)
      selector = unquote(selector)
      prime_project(event, project)
      {:ok, blocked, _} = live(log_in_user(conn, scope.user), ~p"/p/#{project.id}")
      prime_view(event, blocked)
      history = Chat.history(project)
      Application.put_env(:clay, :hosted, true)
      for _ <- 1..6, do: assert(:ok = Admission.check(:turns, scope, conn.remote_ip))
      refute has_element?(blocked, "#flash-error")

      dispatch(blocked, event, selector)

      assert has_element?(blocked, "#flash-error", "Too many attempts")
      assert Chat.history(project) == history
      assert Clay.Jobs.list(project.id) == []
      refute_receive {:agent_request, _, _}
      Application.put_env(:clay, :hosted, false)

      allowed_scope = Scope.for_user(user_fixture())
      allowed_project = project_fixture(allowed_scope)
      prime_project(event, allowed_project)

      {:ok, allowed, _} =
        live(log_in_user(conn, allowed_scope.user), ~p"/p/#{allowed_project.id}")

      prime_view(event, allowed)
      dispatch(allowed, event, selector)

      if event == "upload_media", do: assert(%{success: 1} = Oban.drain_queue(queue: :pipeline))

      assert_receive {:agent_request, text, _images}, to_timeout(second: 15)
      assert text =~ unquote(expected)
      refute has_element?(allowed, "#flash-error")
    end
  end

  test "project creation stops before creating files", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    File.write!(Clay.Thumbnails.path(project), "fixture thumbnail")
    File.touch!(Clay.Thumbnails.path(project), System.os_time(:second) + 60)
    {:ok, view, _} = live(log_in_user(conn, scope.user), ~p"/")
    Application.put_env(:clay, :hosted, true)
    for _ <- 1..6, do: assert(:ok = Admission.check(:turns, scope, conn.remote_ip))
    view |> form("#make", text: "Another project") |> render_submit()
    assert has_element?(view, "#flash-error", "Too many attempts")
    assert [^project] = Projects.list(scope)
  end

  defp dispatch(view, "send", selector),
    do: view |> form(selector, text: "make a cube") |> render_submit()

  defp dispatch(view, "upload_media", selector),
    do: view |> form(selector, build: "true", agent: "true") |> render_submit()

  defp dispatch(view, "answer", selector), do: view |> element(selector) |> render_click()

  defp dispatch(view, event, selector) do
    # These guard probes deliberately fake controls absent from this minimal scene.
    refute has_element?(view, selector)
    forged = if event == "quick", do: %{"prompt" => "render"}, else: %{}
    render_click(view, event, forged)
  end

  defp prime_project("answer", project) do
    Chat.append(project, :question, text: "Which lock?", options: ["Tongue", "Screws"])
  end

  defp prime_project("guide_ask", project) do
    for id <- ["base", "lid"] do
      {:ok, _} =
        Clay.Scene.put_object(project, %{
          "id" => id,
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
        })
    end

    path = Clay.Mechanics.report_path(project)
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Jason.encode!(%{
        "issues" => [
          %{"message" => "Bolt cannot seat", "code" => "blocked", "severity" => "error"}
        ],
        "options" => %{},
        "input_hash" => "fixture"
      })
    )
  end

  defp prime_project("scene_fix", project),
    do: File.write!(Path.join(project.dir, ".clay/scene.json"), "{broken")

  defp prime_project(_, _), do: :ok

  # Complete a controlled job through the real LiveView async callback.
  defp prime_view("fit_ask", view) do
    supervisor = start_supervised!(Task.Supervisor, id: view.pid)

    report = %{
      "pairs" => [%{"other" => "bolt", "part" => "seat", "status" => "blocked"}],
      "verdict" => "The bolt cannot seat"
    }

    :sys.replace_state(view.pid, fn state ->
      socket =
        Phoenix.LiveView.start_async(state.socket, :fit, fn -> {:ok, report} end,
          supervisor: supervisor
        )

      %{state | socket: socket}
    end)

    render_async(view)
  end

  defp prime_view("upload_media", view) do
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-media") |> render_click()

    upload =
      file_input(view, "#media-upload", :media, [
        %{name: "tetra.stl", content: tetrahedron(), type: "application/octet-stream"}
      ])

    assert render_upload(upload, "tetra.stl")
  end

  defp prime_view("guide_ask", view) do
    view |> element("#menu-guide") |> render_click()
  end

  defp prime_view(_, _), do: :ok

  defp tetrahedron do
    faces = [
      [[0, 0, 0], [0, 10, 0], [10, 0, 0]],
      [[0, 0, 0], [10, 0, 0], [0, 0, 10]],
      [[0, 0, 0], [0, 0, 10], [0, 10, 0]],
      [[10, 0, 0], [0, 10, 0], [0, 0, 10]]
    ]

    body =
      Enum.map_join(faces, "\n", fn vertices ->
        lines = Enum.map_join(vertices, "\n", &"vertex #{Enum.join(&1, " ")}")
        "facet normal 0 0 0\nouter loop\n#{lines}\nendloop\nendfacet"
      end)

    "solid tetra\n#{body}\nendsolid tetra\n"
  end
end
