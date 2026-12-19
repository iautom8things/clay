defmodule ClayWeb.StudioShellTest do
  # shared: application config claude, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  import Clay.FakeAgentCLI
  alias Clay.{Assembly, History, Project, Projects}
  alias Clay.Workpad.Drafts

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    dir = Path.join(tmp, "studio_shell")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "main.scad"), "width = 20; // [10:1:50]\ncube(width);\n")

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{version: 1_794_049_888_009, objects: [], negatives: [], collisions: []})
    )

    %{project: Projects.get!("studio_shell")}
  end

  @tag spec: "clay.studio_shell.floating"
  test "floating capsules and collapse preserve the mounted conversation", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#place-trigger[popovertarget=area-switcher]")
    assert has_element?(view, "#area-switcher[popover=auto] #area-main[aria-pressed=true]")
    assert has_element?(view, "#project-sheet-panel.shell-sheet")
    assert has_element?(view, "#shell-controls[phx-hook=StudioShell]")
    assert has_element?(view, "#collapse-conversation[phx-click]")
    assert has_element?(view, "#talk-pill[hidden]")
    assert has_element?(view, "#chat-entries[phx-update=stream]")
    refute has_element?(view, ".shell-areas, .shell-activity")
  end

  @tag spec: ["clay.studio_shell.destinations", "clay.model_choice.project"]
  test "Talk, Parts and Checks expose Tune, media, tools and the model sheet", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#tab-chat", "Talk")
    assert has_element?(view, "#tab-objects", "Parts")
    assert has_element?(view, "#tab-checks", "Checks")
    assert has_element?(view, "#chat-panel .kc-dock #agent-choice")
    view |> element("#tab-objects") |> render_click()
    assert has_element?(view, "#parts-sections #tab-tune")
    assert has_element?(view, "#parts-sections #tab-media")
    view |> element("#tab-checks") |> render_click()
    assert has_element?(view, "#checks-panel #checks-feed", "Main")
    refute has_element?(view, "#checks-feed", "1794049888009")
    refute has_element?(view, "#checks-feed", "Geometry")
    assert has_element?(view, "#checks-mechanics", "Not measured")
    assert has_element?(view, "#checks-export", "Not measured")
    assert has_element?(view, "#command-history")
    assert has_element?(view, "#command-plugins")
    assert has_element?(view, "#studio-commands[phx-hook=StudioCommands]")
  end

  @tag spec: "clay.studio_shell.url_compatibility"
  test "old tabs, selection and sheets retain their route semantics", %{
    conn: conn,
    project: project
  } do
    for {tab, panel} <- [
          {"objects", "objects-tab"},
          {"area", "area-panel"},
          {"tune", "tune-tab"},
          {"media", "media-tab"},
          {"checks", "checks-panel"}
        ] do
      {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=#{tab}")
      assert has_element?(view, "##{panel}")

      assert has_element?(
               view,
               "#tab-#{if tab == "checks", do: "checks", else: "objects"}[aria-selected=true]"
             )

      if tab == "area" do
        assert has_element?(view, "#area-panel")
        refute has_element?(view, "#add-object")
        assert :sys.get_state(view.pid).socket.assigns.url_state == %{"tab" => "area"}
        {:ok, reloaded, _} = live(conn, ~p"/p/#{project.id}?tab=area")
        assert has_element?(reloaded, "#area-panel")
        refute has_element?(reloaded, "#add-object")
      end
    end

    for {sheet, selector} <- [{"history", "#history-sheet"}, {"add", "#add-sheet"}] do
      path = ~p"/p/#{project.id}?sheet=#{sheet}"
      {:ok, view, _} = live(conn, path)
      render_async(view)
      assert has_element?(view, selector <> "[data-show=true]")
      {:ok, reloaded, _} = live(conn, path)
      render_async(reloaded)
      assert has_element?(reloaded, selector <> "[data-show=true]")
    end

    {:ok, fallback, _} = live(conn, ~p"/p/#{project.id}?tab=foreign&sel=missing&sheet=foreign")
    assert has_element?(fallback, "#tab-chat[aria-selected=true]")
    refute has_element?(fallback, "#inspector-back")
  end

  @tag spec: ["clay.studio_shell.destinations", "clay.studio_shell.phone"]
  test "plugin failure has one operation entry and a signal outside Talk and tool takeovers", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    id = Clay.Jobs.start(project.id, "plugin", fn _ -> {:error, "Texture failed to finish"} end)
    Clay.Jobs.update(id, stage: "Texture: building", fraction: 0.5)
    assert has_element?(view, "#chat #job-#{id}[data-status=running]")
    view |> element("#quick-texture") |> render_click()
    assert has_element?(view, "#texture-panel")
    assigns = :sys.get_state(view.pid).socket.assigns
    busy_texture = %{assigns.texture | busy: true}
    jobs = Clay.Jobs.list(project.id)
    assert ClayWeb.Project.Stage.entry_jobs(jobs, "chat", busy_texture, nil, nil) == []

    html =
      render_component(&ClayWeb.Project.Parts.tools/1,
        texture: busy_texture,
        scene: assigns.scene,
        texture_image_upload: assigns.uploads.texture_image,
        jobs: jobs,
        project: project,
        coloring: nil,
        curve_split: nil
      )

    assert LazyHTML.from_fragment(html)
           |> LazyHTML.query("#texture-panel .tx-busy")
           |> LazyHTML.to_tree() != []

    assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)
    assert has_element?(view, "#job-failures", "1 failed operation")
    assert has_element?(view, "#job-failures[data-job-signal][phx-value-tab=chat]")
    assert has_element?(view, "#chat #job-#{id}[data-status=error]")
    refute has_element?(view, "#stage-jobs")
    view |> element("#job-failures") |> render_click()
    refute has_element?(view, "#texture-panel")
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    assert has_element?(view, "#job-#{id}-reason[aria-controls=job-#{id}-why]")
    assert has_element?(view, "#job-#{id}-why[hidden]", "Texture failed to finish")
    view |> element("#tab-objects") |> render_click()
    assert has_element?(view, "#job-failures")
    view |> element("#job-failures") |> render_click()
    view |> element("#job-#{id}-dismiss") |> render_click()
    refute has_element?(view, "#job-#{id}")
    refute has_element?(view, "#job-failures")
  end

  @tag spec: [
         "clay.studio_shell.destinations",
         "clay.drafting_views.controls_hidden",
         "clay.drafting_views.switcher"
       ]
  test "draft Parts and Checks stay reachable without allowing Main edits", %{
    conn: conn,
    project: project
  } do
    result =
      Clay.MCP.Tools.call(
        "open_draft",
        %{"name" => "Sliding lid"},
        project.id,
        %Clay.MCP.LocalActor{tenant_id: project.tenant_id, project_id: project.id}
      )

    refute result.isError
    [meta] = Drafts.list(project)
    draft = Drafts.project(project, meta)
    File.mkdir_p!(Project.path(draft, "out"))

    File.write!(
      Assembly.manifest_path(draft),
      Jason.encode!(%{version: "draft-hash", objects: [], negatives: [], collisions: []})
    )

    previous_cli = Application.fetch_env(:clay, :claude)

    on_exit(fn ->
      case previous_cli do
        {:ok, value} -> Application.put_env(:clay, :claude, value)
        :error -> Application.delete_env(:clay, :claude)
      end
    end)

    Clay.Chat.subscribe(project.id)
    start_supervised!({Clay.Agent, project.id})
    start_comment_turn(project, project.dir)
    turn = Clay.Agent.activity(project.id)["turn_id"]
    hold = Jason.encode!(%{project: project.id, turn: turn, area: "draft:" <> meta["id"]})

    for _ <- 1..2 do
      held_conn = put_connect_params(conn, %{"area_hold" => hold})
      {:ok, held_view, _} = live(held_conn, ~p"/p/#{project.id}?tab=area")
      assert has_element?(held_view, "#viewer[data-area='#{meta["id"]}']")
      assert has_element?(held_view, "#area-panel")
      refute has_element?(held_view, "#add-object")
      assert :sys.get_state(held_view.pid).socket.assigns.url_state == %{"tab" => "area"}
      GenServer.stop(held_view.pid)
    end

    assert :ok = Clay.Agent.stop_turn(project.id)

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#area-#{meta["id"]}") |> render_click()
    view |> element("#tab-objects") |> render_click()
    assert has_element?(view, "#area-panel")
    refute has_element?(view, "#add-object")
    view |> element("#tab-checks") |> render_click()
    assert has_element?(view, "#checks-feed", "Sliding lid")
    refute has_element?(view, "#checks-feed", "draft-hash")
    refute has_element?(view, "#checks-run-fit")
    assert has_element?(view, "#command-print:not([disabled])")
    assert has_element?(view, "#command-texture[disabled]")
  end

  @tag spec: "clay.studio_shell.phone"
  test "the phone keeps detents, composer and collapse controls in one sheet", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    assert has_element?(view, "#project-sheet[data-detents='peek medium large']")
    assert has_element?(view, "#project-sheet-panel[data-detent=medium] #composer-form #composer")
    assert has_element?(view, "#project-sheet-panel [data-sheet-grabber]")
    assert has_element?(view, "#project-sheet-panel #collapse-conversation")
    assert has_element?(view, "#shell-controls #talk-pill")
  end

  @tag spec: "clay.studio_shell.destinations"
  test "Checks keeps stale mechanics findings without showing internal hashes", %{
    conn: conn,
    project: project
  } do
    report = Clay.Mechanics.report_path(project)
    File.mkdir_p!(Path.dirname(report))

    File.write!(
      report,
      Jason.encode!(%{
        "input_hash" => "old-measured-hash",
        "issues" => [
          %{
            "severity" => "warning",
            "code" => "clearance",
            "message" => "The lid needs clearance (old-measured-hash)"
          }
        ]
      })
    )

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}?tab=checks")
    assert has_element?(view, "#checks-mechanics[data-stale=true]", "Stale")
    refute has_element?(view, "#checks-mechanics", "old-measured-hash")
    assert has_element?(view, "#checks-mechanics", "The lid needs clearance")
    assert has_element?(view, "#checks-feed", "Main")
    File.write!(report, Jason.encode!(%{"input_hash" => "new-measured-hash", "issues" => []}))
    send(view.pid, {:viewer, :scene, %{"version" => "new-geometry", "objects" => []}})
    assert has_element?(view, "#checks-mechanics", "No findings in this report")
    refute has_element?(view, "#checks-mechanics", "new-measured-hash")
    assert has_element?(view, "#checks-feed", "Main")
    refute has_element?(view, "#checks-feed", "new-geometry")
  end

  @tag spec: ["clay.studio_shell.destinations", "clay.studio_shell.checked_targets"]
  test "routed Checks uses part names and keeps internal identities out of panel text", ctx do
    hash = String.duplicate("a1", 32)
    ids = ["internal_base_17", "internal_lid_23"]
    matrix = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]

    rows =
      for {id, name} <- Enum.zip(ids, ["Base", "Lid"]) do
        %{
          "id" => id,
          "name" => name,
          "role" => "part",
          "h" => hash,
          "url" => "/files/studio_shell/.clay/out/objects/#{id}.stl",
          "matrix" => matrix
        }
      end

    assert :ok =
             Clay.Scene.save(
               ctx.project,
               Clay.Scene.from_map(%{
                 "objects" =>
                   Enum.map(
                     rows,
                     &Map.put(&1, "source", %{"type" => "scad", "file" => "main.scad"})
                   )
               })
             )

    File.write!(
      Assembly.manifest_path(ctx.project),
      Jason.encode!(%{version: 1_794_049_888_009, objects: rows, negatives: [], collisions: []})
    )

    issue = %{
      "objects" => ids,
      "severity" => "warning",
      "message" =>
        "internal_lid_23 needs clearance from internal_base_17. Geometry 1794049888009, #{hash}, /tmp/.clay/out/part.stl and .clay/out/report.json."
    }

    report = %{"input_hash" => hash, "render_key" => hash, "issues" => [issue]}

    for file <- [
          Clay.Mechanics.report_path(ctx.project),
          Path.join(Clay.Export.dir(ctx.project), "report.json")
        ] do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, Jason.encode!(report))
    end

    metadata = Project.path(ctx.project, "out/objects/internal_lid_23.json")
    File.mkdir_p!(Path.dirname(metadata))
    File.write!(metadata, Jason.encode!(%{key: hash, printability: report}))

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=checks")

    assert has_element?(
             view,
             "#checks-mechanics[data-stale=true]",
             "Lid needs clearance from Base"
           )

    assert has_element?(view, "#checks-export", "Lid needs clearance from Base")
    assert has_element?(view, "#checks-printability-internal_lid_23", "Lid")
    assert has_element?(view, "#checks-report-internal_lid_23-frame-internal_lid_23", "Show Lid")

    panel = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#checks-panel")
    assert_clean_checks_text(panel, ids)

    [payload] =
      panel
      |> LazyHTML.query("#checks-report-internal_lid_23-frame-internal_lid_23")
      |> LazyHTML.attribute("data-check-target")

    assert %{"id" => "internal_lid_23", "h" => ^hash, "checked_hash" => ^hash} =
             Jason.decode!(payload)

    assigns = :sys.get_state(view.pid).socket.assigns

    keys =
      ~w(tab guide guide_step project jobs area objects manifest fit fit_basis printability export)a

    fit = %{"pairs" => [%{"other" => hd(ids), "part" => List.last(ids), "status" => "tight"}]}

    fit_panel =
      render_component(
        &ClayWeb.Project.Checks.panel/1,
        assigns |> Map.take(keys) |> Map.put(:fit, fit)
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#checks-panel")

    assert LazyHTML.query(fit_panel, "#checks-fit-internal_base_17-internal_lid_23")
           |> LazyHTML.text() =~ "Base · Lid"

    assert_clean_checks_text(fit_panel, ids)
  end

  @tag spec: "clay.studio_shell.destinations"
  test "Checks preserves fractions in part names while redacting paths and versions" do
    plywood = "3/4 in plywood"
    screw = "#8 x 3/4 in flat head wood screw"
    labels = %{"internal_plywood" => plywood, "internal_screw" => screw}
    hash = String.duplicate("b2", 32)
    uuid = "123e4567-e89b-12d3-a456-426614174000"
    numeric_id = "1794049888009"

    paths = [
      "/home/maker/designs/bracket.stl",
      "/tmp/x/y.stl",
      "C:\\x\\y",
      ".clay/out/report.json",
      "models/bracket.scad"
    ]

    for {plywood_ref, screw_ref} <- [
          {"internal_plywood", "internal_screw"},
          {plywood, screw}
        ] do
      issue = %{
        "message" =>
          "#{screw_ref} needs clearance from #{plywood_ref}. Use 1/2\" clearance. " <>
            "Files: #{Enum.join(paths, ", ")}; versions: #{hash}, #{uuid}, Geometry #{numeric_id}"
      }

      finding =
        render_component(&ClayWeb.Project.Checks.finding/1,
          id: "checks-mechanics",
          labels: labels,
          report: %{"issues" => [issue]}
        )
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#checks-mechanics p")
        |> LazyHTML.text()
        |> String.trim()

      assert finding ==
               "#{screw} needs clearance from #{plywood}. Use 1/2\" clearance. " <>
                 "Files: #{Enum.map_join(paths, ", ", fn _ -> "the design file" end)}; " <>
                 "versions: this version, this version, this version"
    end
  end

  defp assert_clean_checks_text(panel, ids) do
    text = LazyHTML.text(panel)
    refute text =~ ~r/\b[[:xdigit:]]{64}\b/i
    refute text =~ ~r/\b\d{13,}\b/
    refute text =~ "Geometry"
    refute text =~ "Checked hash"
    refute text =~ ".clay/"
    refute text =~ "/tmp/"
    for id <- ids, do: refute(text =~ id)
  end

  @tag spec: "clay.studio_shell.floating"
  test "the frame renders client controls without unmounting its content" do
    html =
      render_component(&ClayWeb.Project.Shell.frame/1,
        id: "frame-test",
        inner_block: [
          %{
            inner_block: fn _, _ ->
              Phoenix.HTML.raw("<p id=retained-content>Conversation</p>")
            end
          }
        ]
      )

    doc = LazyHTML.from_fragment(html)
    assert LazyHTML.query(doc, "#frame-test #retained-content") |> LazyHTML.to_tree() != []
    assert LazyHTML.query(doc, "#frame-test #talk-pill[hidden]") |> LazyHTML.to_tree() != []

    assert LazyHTML.query(doc, "#frame-test #shell-controls[phx-update=ignore]")
           |> LazyHTML.to_tree() != []
  end

  @tag spec: "clay.studio_shell.destinations"
  test "a destination command leaves a tool takeover and keeps Talk reachable", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#quick-texture") |> render_click()
    assert has_element?(view, "#texture-panel")
    view |> element("#command-talk") |> render_click()
    refute has_element?(view, "#texture-panel")
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    assert has_element?(view, "#chat-panel #composer")
  end
end
