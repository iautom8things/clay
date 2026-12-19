defmodule ClayWeb.FeedbackTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{History, Projects}
  @moduletag :tmp_dir
  setup :register_and_log_in_local_owner

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    dir = Path.join(tmp, "feedback")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")
    File.write!(Path.join(dir, ".clay/out/scene.json"), ~s({"version":1,"objects":[]}))
    %{project: Projects.get!("feedback")}
  end

  @tag spec: [
         "clay.studio_feedback.ack",
         "clay.studio_feedback.pending",
         "clay.studio_feedback.reconnect"
       ]
  test "each shell clickable uses a feedback control and reconnect recovery cannot replay a job",
       %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")

    for command <- ~w(talk parts tune media checks) do
      view |> element("#command-#{command}") |> render_click()
      doc = view |> render() |> LazyHTML.from_fragment()
      clickables = LazyHTML.query(doc, "#project button[phx-click], #project a[phx-click]")
      assert LazyHTML.attribute(clickables, "phx-click") != []
      css = File.read!("assets/css/shell.css")
      assert css =~ ".shell [phx-click].phx-click-loading"
      assert css =~ ".shell [data-pressed]"
    end

    assert has_element?(view, "#shell-watchdog[hidden] #shell-retry")
    refute has_element?(view, "#shell-retry[phx-click]")
    assert has_element?(view, "#shell-reconnecting[hidden]")
    assert has_element?(view, "#composer-form[phx-submit=send]")
  end

  @tag spec: "clay.studio_shell.destinations"
  test "failed plugin jobs remain visible outside Talk with stage, Why and Dismiss", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")

    job = %{
      id: "failure",
      project: project.id,
      kind: "plugin",
      status: :error,
      stage: "Texture: preparing",
      fraction: 0.2,
      message: "The source geometry changed"
    }

    send(view.pid, {:job, job})
    view |> element("#tab-checks") |> render_click()
    assert has_element?(view, "#job-failures", "1 failed operation")
    refute has_element?(view, "#stage-jobs")
    view |> element("#job-failures") |> render_click()
    assert has_element?(view, "#chat #job-failure[data-status=error]")
    assert has_element?(view, "#job-failure-reason")
    assert has_element?(view, "#job-failure-why", "The source geometry changed")
    assert has_element?(view, "#job-failure-dismiss[phx-value-id=failure]")
  end

  @tag spec: "clay.studio_feedback.pending"
  test "duplicate Render again and Check fit requests do not schedule a second operation" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{rendering: true, render_again: false, fit: :running}
    }

    assert {:noreply, ^socket} =
             ClayWeb.Project.Live.Editing.handle_project_event("render", %{}, socket)

    assert {:noreply, ^socket} =
             ClayWeb.Project.Live.Checks.handle_project_event("check_fit", %{}, socket)
  end
end
