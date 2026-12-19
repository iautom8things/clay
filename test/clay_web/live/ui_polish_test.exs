defmodule ClayWeb.UiPolishTest do
  # shared: application config workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  import Phoenix.LiveViewTest

  alias Clay.{Coloring, Projects, Scene}
  alias Clay.Agent.{Catalog, Usage}
  alias Clay.Scene.Object

  setup :register_and_log_in_local_owner

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_ui_polish_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{tmp: tmp}
  end

  test "Projects index has top nav, filter tabs, archive and delete", %{conn: conn} do
    {:ok, real} = Projects.create("Domino box")
    {:ok, eval_proj} = Projects.create("Eval: hinge test")

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#projects-usage[href='/usage']")
    assert has_element?(view, "#projects-fit[href='/fit']")
    assert has_element?(view, "#projects-filter-mine")
    assert has_element?(view, "#projects-filter-evals")
    assert has_element?(view, "#project-#{real.id}")
    refute has_element?(view, "#project-#{eval_proj.id}")

    view |> element("#projects-filter-evals") |> render_click()
    assert has_element?(view, "#project-#{eval_proj.id}")
    refute has_element?(view, "#project-#{real.id}")

    view |> element("#projects-filter-all") |> render_click()
    assert has_element?(view, "#project-#{real.id}")
    assert has_element?(view, "#project-#{eval_proj.id}")

    # Archive and restore
    view |> element("#project-archive-#{eval_proj.id}") |> render_click()
    refute has_element?(view, "#project-#{eval_proj.id}")
    assert has_element?(view, "#projects-filter-archived")

    view |> element("#projects-filter-archived") |> render_click()
    assert has_element?(view, "#project-#{eval_proj.id}")

    # Delete removes DB row and workspace folder
    view |> element("#project-delete-#{eval_proj.id}") |> render_click()
    view |> element("#project-delete-sheet-confirm") |> render_click()
    refute has_element?(view, "#project-#{eval_proj.id}")
    refute File.exists?(eval_proj.dir)
  end

  test "Usage page renders local dashboard with harnesses and stats", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/usage")
    assert has_element?(view, "#usage-local", "No allowance needed")
    assert has_element?(view, "#usage-local-dashboard")
    assert has_element?(view, "#usage-harness-claude")
    assert has_element?(view, "#usage-harness-codex")
    assert has_element?(view, "#usage-harness-grok")
    assert has_element?(view, "#usage-open-comparisons[href='/comparisons']")
  end

  test "Design page describes signal blue tint instead of terracotta", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/design")
    assert html =~ "signal blue tint"
    refute html =~ "terracotta tint"
  end

  test "Catalog humanizes raw historical model ids and Usage hides expired resets" do
    assert Catalog.label("claude", "claude-fable-5-2", "high") == "Claude · Fable 5.2 · High"
    assert Catalog.label("antigravity", "gemini-4-argon", nil) == "Antigravity · Gemini 4 Argon"

    assert Catalog.label("antigravity", "gemini-3.8-flash", nil) ==
             "Antigravity · Gemini 3.8 Flash"

    past = %{
      "payer" => "plan",
      "backend" => "claude",
      "plan" => %{
        "label" => "Claude plan",
        "window" => "seven_day",
        "used_percent" => 42,
        "resets_at" => "2020-01-01T00:00:00Z"
      }
    }

    line = Usage.plan_line(past, hide_past_reset: true)
    assert line == "Claude plan · 7-day window 42% used."
    refute line =~ "resets"
  end

  test "Colors defaults to Jade White on a blue part instead of Beige" do
    blue = Object.from_map(%{"id" => "box", "role" => "part", "color" => "#2563eb"})
    scene = %Scene{objects: [blue]}
    session = Coloring.session(scene, blue)
    assert session.current["name"] == "PLA Basic Jade White"
    assert session.current["color"] == "#ffffff"
  end

  test "Project page keeps Talk open on part select and defaults Add Object to Shape Part", %{
    conn: conn
  } do
    {:ok, project} = Projects.create("CAD Desk")
    File.write!(Path.join(project.dir, project.main), "cube([40, 30, 20]);\n")

    {:ok, view, _html} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#tab-chat[aria-selected=true]")

    render_hook(view, "viewer:selected", %{"id" => "main"})
    # Talk stays active and shows the compact Part Inspector bar instead of hijacking to Parts.
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    assert has_element?(view, "#talk-part-inspector")
    assert has_element?(view, "#talk-part-inspect")

    # Add sheet defaults to Shape with role Part.
    {:ok, add_view, _html} = live(conn, ~p"/p/#{project.id}?sheet=add")
    assert has_element?(add_view, "#shape-form")
    assert has_element?(add_view, "#shape-form select[name=role] option[value=part][selected]")
  end

  test "open-question option rows wrap without single-line truncation" do
    question = %{
      "id" => "q-long",
      "text" => "Which add-on should Clay design?",
      "options" => [
        "Everything is printed: add a carry cradle, two printed handles, and latch clips"
      ]
    }

    html =
      render_component(&ClayWeb.Chat.Question.open_question/1,
        question: question,
        project: %{static: "/images/kiln/"},
        dismissable: true
      )

    doc = LazyHTML.from_fragment(html)
    assert Enum.count(LazyHTML.query(doc, "button.kc-option .k-row-title")) == 1
    assert Enum.empty?(LazyHTML.query(doc, "button.kc-option .k-row-title.k-trunc"))
  end

  test "dead project load avoids duplicate visible Connecting text and keeps Undo/Redo in menu",
       %{conn: conn} do
    {:ok, project} = Projects.create("Cold Load Box")
    File.write!(Path.join(project.dir, project.main), "cube(10);\n")

    html = conn |> get(~p"/p/#{project.id}") |> html_response(200)
    doc = LazyHTML.from_document(html)

    assert Enum.count(LazyHTML.query(doc, "#viewer [data-studio-progress]")) == 1
    assert Enum.count(LazyHTML.query(doc, "#chat-studio-connecting .sr-only")) == 1
    refute LazyHTML.query(doc, "#chat-studio-connecting") |> LazyHTML.text() =~ "Connecting"

    assert Enum.count(LazyHTML.query(doc, "#project-menu #menu-undo")) == 1
    assert Enum.count(LazyHTML.query(doc, "#project-menu #menu-redo")) == 1
  end

  @tag spec: "clay.studio_shell.palette"
  test "Design page allocates full mobile width for System/Light/Dark segmented control", %{
    conn: conn
  } do
    html = conn |> get(~p"/design") |> html_response(200)
    assert html =~ "w-[12.5rem]"
    refute html =~ ~s(class="w-40 sm:w-[13.5rem])

    assert {:noreply, _} =
             ClayWeb.DesignLive.handle_event("studio_resume", %{}, %Phoenix.LiveView.Socket{})
  end
end
