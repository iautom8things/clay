defmodule ClayWeb.PrintModeTest do
  # The workspace is app config, so tests that swap it can't run alongside each other.
  # shared: application config bambu_cli, bambu_profiles_root, hosted, plugins_dir and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Jobs, Plates, Projects, Settings}
  alias Clay.Test.PlatesFixture

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_print_mode_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    dir = Path.join(tmp, "zt_print")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_print.scad"), "cube(10);\n")
    # A manifest, so mounting doesn't start a render.
    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    %{project: Projects.get!("zt_print")}
  end

  setup ctx do
    if ctx[:bambu_fixture],
      do: Clay.ExportFixtures.configure_bambu(ctx.project.dir, ["x1c", "a1mini"])

    :ok
  end

  defp printable(project) do
    old_cli = Application.get_env(:clay, :bambu_cli)
    Application.put_env(:clay, :bambu_cli, nil)
    on_exit(fn -> Application.put_env(:clay, :bambu_cli, old_cli) end)

    Clay.Scene.save(
      project,
      Clay.Scene.from_map(%{
        "objects" => [
          %{
            "id" => "box",
            "name" => "Box",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "zt_print.scad"},
            "print" => %{"rotate" => [0, 0, 0]}
          }
        ]
      })
    )
  end

  defp stale_extras(project) do
    cli = Clay.Export.cli()
    printable(project)
    Application.put_env(:clay, :bambu_cli, cli)
    assert is_binary(cli) and File.regular?(cli), "Bambu CLI is required to exercise export hooks"
    assert {:ok, _} = Clay.Assembly.render(project, views: false)
    old_mesh = Clay.Plugins.Runs.sha256(Clay.Assembly.stl_path(project, "box"))

    print_extras_plugin()

    scene = Clay.Scene.load(project)
    [part] = scene.objects

    extras = %{
      "mesh_sha256" => old_mesh,
      "seam" => %{"position" => "back", "note" => "Hidden rear edge."}
    }

    Clay.Scene.save(project, %{
      scene
      | objects: [%{part | print: Map.put(part.print, "extras", %{"print_extras" => extras})}]
    })

    File.write!(Path.join(project.dir, "zt_print.scad"), "cube([12, 10, 10]);")
  end

  defp print_extras_plugin do
    previous = Application.fetch_env!(:clay, :plugins_dir)
    Application.put_env(:clay, :plugins_dir, Path.expand("plugins"))
    Clay.Plugins.Registry.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous)
      Clay.Plugins.Registry.reload()
    end)
  end

  defp refute_print_internals(view) do
    text = view |> element("#print") |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

    for internal <- [
          "print_extras",
          "print extras",
          "plugin_run",
          "plugin run",
          "export_laser",
          "params",
          "mesh_sha256",
          "{",
          "}"
        ],
        do: refute(text =~ internal)
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: [
         "clay.print_flow.errors",
         "clay.print_flow.scope",
         "clay.print_export.layout_before_export",
         "clay.ui_feedback.pending_controls"
       ]
  test "cold Main unsupported paint material falls back to PLA with a warning and downloadable 3MF",
       ctx do
    cli = Clay.Export.cli()
    printable(ctx.project)
    Application.put_env(:clay, :bambu_cli, cli)
    print_extras_plugin()
    Settings.put_preferences(ctx.scope, %{"printer" => "a1mini"})
    scene = Clay.Scene.load(ctx.project)
    [part] = scene.objects
    paint = [%{"material" => "abs", "color" => "#ff0000"}]
    extras = %{"print_extras" => %{"paint" => paint, "filaments" => paint}}

    Clay.Scene.save(ctx.project, %{
      scene
      | objects: [%{part | print: Map.put(part.print, "extras", extras)}]
    })

    before = Clay.History.fingerprint(ctx.project)
    scene_before = Clay.Scene.load(ctx.project)
    assert Plates.last(ctx.project) == nil
    assert Clay.Export.last(ctx.project) == nil

    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print")
    view |> element("#print-button") |> render_click()
    Oban.drain_queue(queue: :pipeline)
    assert has_element?(view, "#export-body[data-state=busy]")
    Oban.drain_queue(queue: :exports)

    report = Clay.Export.last(ctx.project)
    assert is_binary(report["file"])
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))

    assert Enum.any?(
             report["issues"],
             &(&1["code"] == "material_fallback" && &1["severity"] == "warning")
           )

    assert has_element?(view, "#export-body[data-state=ready]")
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    assert has_element?(view, "#print-quick-download #print-quick-stls-zip")
    refute has_element?(view, "#plates-failed")
    refute_print_internals(view)
    assert Clay.History.fingerprint(ctx.project) == before
    assert Clay.Scene.load(ctx.project) == scene_before
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: ["clay.print_flow.errors", "clay.print_flow.scope"]
  test "cold Main unsupported base material falls back to PLA with warning and keeps 3MF downloadable",
       ctx do
    cli = Clay.Export.cli()
    stale_extras(ctx.project)
    Application.put_env(:clay, :bambu_cli, cli)
    Settings.put_preferences(ctx.scope, %{"printer" => "a1mini"})
    scene = Clay.Scene.load(ctx.project)
    [part] = scene.objects

    Clay.Scene.save(ctx.project, %{
      scene
      | objects: [%{part | print: Map.put(part.print, "material", "abs")}]
    })

    before = Clay.History.fingerprint(ctx.project)
    assert Plates.last(ctx.project) == nil
    assert Clay.Export.last(ctx.project) == nil
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    Oban.drain_queue(queue: :pipeline)
    render(view)
    Oban.drain_queue(queue: :exports)

    report = Clay.Export.last(ctx.project)
    assert is_binary(report["file"])
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))

    assert Enum.any?(
             report["issues"],
             &(&1["code"] == "material_fallback" && &1["severity"] == "warning")
           )

    assert has_element?(view, "#export-body[data-state=ready]")
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    refute has_element?(view, "#plates-failed")
    refute_print_internals(view)
    assert Clay.History.fingerprint(ctx.project) == before

    result =
      Clay.ExportFixtures.run_export(ctx.project, fn ->
        Clay.MCP.Tools.Export.run("export_print", %{"slice" => false}, ctx.project)
      end)

    refute result.isError
    assert Enum.map_join(result.content, &Map.get(&1, :text, "")) =~ "fell back to PLA"
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: ["clay.print_flow.errors", "clay.print_flow.source", "clay.print_flow.scope"]
  test "a stale draft omits the failing extras hook with a warning and delivers the 3MF", ctx do
    {:ok, meta} = Clay.Workpad.Drafts.open(ctx.project, "Seam draft")
    draft = Clay.Workpad.Drafts.project(ctx.project, meta)
    File.write!(Path.join(draft.dir, "zt_print.scad"), "cube(10);")
    stale_extras(draft)
    before = Clay.History.fingerprint(draft)
    main_before = Clay.History.fingerprint(ctx.project)
    scene_before = Clay.Scene.load(draft)
    source = meta["id"]

    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?#{%{tab: "print", source: source}}")
    Oban.drain_queue(queue: :exports)
    assert has_element?(view, "#print-source-picker option[value='#{source}'][selected]")
    assert has_element?(view, "#print-extras-warning")
    assert has_element?(view, "#export-body[data-state=ready]")
    refute has_element?(view, "#plates-failed")
    refute_print_internals(view)

    report = Clay.Export.last_source(ctx.project, source)
    assert report["scope"] == "draft"
    assert report["source"] == source
    assert report["extras_failed"] == true
    assert is_binary(report["file"])
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    assert Clay.History.fingerprint(draft) == before
    assert Clay.History.fingerprint(ctx.project) == main_before
    assert Clay.Scene.load(draft) == scene_before
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: [
         "clay.print_flow.errors",
         "clay.print_flow.two_presses",
         "clay.print_export.package_identity",
         "clay.cut_connector_workflow.local_only_guard"
       ]
  test "paint beyond the printer slots clamps slots with a warning and delivers the 3MF",
       ctx do
    stale_extras(ctx.project)
    Settings.put_preferences(ctx.scope, %{"printer" => "a1mini"})
    scene = Clay.Scene.load(ctx.project)
    [part] = scene.objects

    paint =
      for color <- ~w(#000000 #ff0000 #00ff00 #0000ff),
          do: %{"material" => "pla", "color" => color}

    extras =
      part.print["extras"]["print_extras"] |> Map.merge(%{"paint" => paint, "filaments" => paint})

    print = Map.put(part.print, "extras", %{"print_extras" => extras})
    Clay.Scene.save(ctx.project, %{scene | objects: [%{part | color: "#ffffff", print: print}]})
    before = Clay.Scene.load(ctx.project)
    assert {:ok, _} = Plates.run(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print")
    view |> element("#print-button") |> render_click()
    Oban.drain_queue(queue: :exports)

    report = Clay.Export.last(ctx.project)
    assert is_binary(report["file"])
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))
    assert length(report["filaments"]) <= 4

    assert Enum.any?(
             report["issues"],
             &(&1["code"] == "ams_slots_clamped" && &1["severity"] == "warning")
           )

    assert has_element?(view, "#export-body[data-state=ready]")
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    assert Clay.Scene.load(ctx.project) == before
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: "clay.print_flow.errors"
  test "export_print omits failing stale extras hook with a warning and still writes the 3MF",
       ctx do
    stale_extras(ctx.project)

    result =
      Clay.ExportFixtures.run_export(ctx.project, fn ->
        Clay.MCP.Tools.Export.run("export_print", %{"slice" => false}, ctx.project)
      end)

    refute result.isError
    text = Enum.map_join(result.content, &Map.get(&1, :text, ""))
    assert text =~ "changed since its seam plan was set"
    report = Clay.Export.last(ctx.project)
    assert is_binary(report["file"])
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))

    assert Enum.any?(
             report["issues"],
             &(&1["code"] == "extras_failed" && &1["severity"] == "warning")
           )
  end

  @tag :openscad
  @tag spec: ["clay.print_flow.two_presses", "clay.print_flow.ios_save", "clay.print_flow.advice"]
  test "opening starts one chain and an early second press delivers its warning-bearing file",
       ctx do
    printable(ctx.project)
    assert Plates.last(ctx.project) == nil
    assert Clay.Export.last(ctx.project) == nil
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print")
    view |> element("#print-button") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}?tab=print", 2000)
    view |> element("#print-download") |> render_click()
    assert has_element?(view, "#print-download", "armed")
    assert %{success: 1} = Oban.drain_queue(queue: :pipeline)
    assert has_element?(view, "#export-body[data-state=busy]")

    assert [%{kind: "plates", status: :done}, %{id: id, kind: "export"}] =
             Jobs.list(ctx.project.id)

    for {stage, label} <- [
          {"rendering parts", "Render"},
          {"slicing 1 plate in Bambu Studio", "Slice"}
        ] do
      Jobs.update(id, stage: stage)
      assert has_element?(view, "#print-delivery-card #print-stages li[aria-current=step]", label)
    end

    assert has_element?(view, "#print-download", "armed")
    assert %{success: 1} = Oban.drain_queue(queue: :exports)
    report = Clay.Export.last(ctx.project)
    assert report["job_id"] == id
    assert_push_event(view, "print:deliver", %{url: url, package: package})
    assert url =~ report["export_id"]
    assert package == report["export_id"]
    assert has_element?(view, "#export-body[data-state=ready]")
    assert has_element?(view, "#print-advice-0", "No Bambu CLI")
    assert has_element?(view, "#print-ready:not([open]) > summary", "Advice never blocks a print")
    refute has_element?(view, "#print-ready .k-status[data-tone=warn]")

    assert has_element?(
             view,
             "#print-delivery-card #print-stages li[data-state=complete]",
             "Render"
           )

    assert has_element?(view, "#print-stages li[data-state=external]", "Slice")
    assert has_element?(view, "#print-download[href*='#{package}']")
    assert length(Jobs.list(ctx.project.id)) == 2
    assert length(plates_jobs(ctx.project)) == 1
    assert Enum.count(Jobs.list(ctx.project.id), &(&1.kind == "export")) == 1
    assert has_element?(view, "#print-parts")
    assert has_element?(view, "#print-filament")
    assert has_element?(view, "#print-bom[download]")
    assert has_element?(view, "#print-makerworld[download]")
  end

  @tag spec: "clay.print_flow.two_presses"
  test "Mac Open arms its destination and Download can replace that intent", ctx do
    PlatesFixture.cache!(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")

    refute has_element?(view, "#print-open")

    view
    |> element("#export-print-delivery")
    |> render_hook("print_client", %{
      "platform" => "MacIntel",
      "user_agent" => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
      "touch_points" => 0
    })

    if Clay.Hosted.mac?() do
      view |> element("#print-open") |> render_click()
      assert has_element?(view, "#print-open", "Open when ready · armed")
      view |> element("#print-download") |> render_click()
      assert has_element?(view, "#print-download", "Download when ready · armed")
      assert has_element?(view, "#print-open", "Open in Bambu Studio")
    else
      refute has_element?(view, "#print-open")
    end
  end

  @tag spec: ["clay.print_flow.two_presses", "clay.print_flow.ios_save"]
  test "unknown and non-Mac clients cannot arm Open, including desktop-mode iPad", ctx do
    PlatesFixture.cache!(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    delivery = element(view, "#export-print-delivery")

    for client <- [
          nil,
          %{
            "platform" => "Linux x86_64",
            "user_agent" => "Mozilla/5.0 (X11; Linux x86_64)",
            "touch_points" => 0
          },
          %{
            "platform" => "iPhone",
            "user_agent" => "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)",
            "touch_points" => 5
          },
          %{
            "platform" => "MacIntel",
            "user_agent" => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
            "touch_points" => 5
          }
        ] do
      if client, do: render_hook(delivery, "print_client", client)
      refute has_element?(view, "#print-open")
      # No Open control exists for these clients. Fake it to prove refusal.
      view |> with_target("#export-body") |> render_click("print_open", %{})
      refute has_element?(view, "#print-download", "armed")
    end

    # Legacy delivery handlers have no client emitter. Fake them to prove fallback.
    view |> with_target("#export-body") |> render_click("print_delivery", %{"delivery" => "open"})
    view |> with_target("#export-body") |> render_click("print_deliver", %{})
    assert has_element?(view, "#print-download", "Download when ready · armed")
  end

  @tag :openscad
  @tag spec: ["clay.print_flow.two_presses", "clay.print_flow.scope"]
  test "a cached package downloads directly and plate edits require an explicit slice", ctx do
    printable(ctx.project)
    assert {:ok, report} = Clay.Export.run(ctx.project, slice: false)
    PlatesFixture.cache!(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    assert Jobs.list(ctx.project.id) == []

    render_hook(view, "plates_place", %{
      "id" => "lid",
      "plate" => 2,
      "at" => [60, 70],
      "turn_z" => 0
    })

    assert_push_event(view, "print:reset", %{target: "export-print"})

    assert has_element?(
             view,
             "#print-download[href*='#{report["export_id"]}']",
             "Download existing print file"
           )

    assert has_element?(view, "#print-stale-notice")
    assert Jobs.list(ctx.project.id) == []
    view |> element("#print-reslice") |> render_click()
    assert [%{id: id, kind: "export"}] = Jobs.list(ctx.project.id)
    Oban.drain_queue(queue: :exports)
    assert {:ok, next} = Clay.Export.PrintJob.await(id)
    assert next["predecessor"] == report["export_id"]
    assert has_element?(view, "#print-download[href*='#{next["export_id"]}']")
  end

  @tag :openscad
  @tag spec: "clay.print_flow.two_presses"
  test "changing the printer keeps existing 3MF downloadable and offers Slice latest for the new printer",
       ctx do
    printable(ctx.project)
    assert {:ok, report} = Clay.Export.run(ctx.project, slice: false)
    PlatesFixture.cache!(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    view |> form("#print-printer", %{"printer" => "a1mini"}) |> render_change()
    Oban.drain_queue(queue: :pipeline)

    assert has_element?(
             view,
             "#print-download[href*='#{report["export_id"]}']",
             "Download existing print file"
           )

    assert has_element?(view, "#print-reslice", "Slice latest")
    view |> element("#print-reslice") |> render_click()
    Oban.drain_queue(queue: :exports)
    next = Clay.Export.last(ctx.project)
    assert next["printer_id"] == "a1mini"
    assert next["predecessor"] == report["export_id"]
    assert has_element?(view, "#print-download[href*='#{next["export_id"]}']")
  end

  @tag :openscad
  @tag spec: "clay.print_flow.errors"
  test "a part larger than the bed centres on its own plate with a warning and downloadable 3MF",
       ctx do
    printable(ctx.project)
    File.write!(Path.join(ctx.project.dir, "zt_print.scad"), "cube([500, 500, 10]);")
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    Oban.drain_queue(queue: :pipeline)
    render(view)
    Oban.drain_queue(queue: :exports)
    report = Clay.Export.last(ctx.project)
    assert is_binary(report["file"])
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))

    assert Enum.any?(
             report["issues"],
             &(&1["code"] == "bed_overflow" && &1["severity"] == "warning" &&
                 &1["message"] =~ "500 x 500 mm")
           )

    assert has_element?(view, "#export-body[data-state=ready]")
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    refute has_element?(view, "#plates-failed")
    refute_print_internals(view)
  end

  @tag spec: "clay.print_flow.errors"
  test "layout job diagnostics stay out of Print while retry and Undo remain", ctx do
    layout = PlatesFixture.cache!(ctx.project)
    {:ok, _} = Plates.place(ctx.project, layout, "lid", 2, [60, 70], 0)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    view |> element("#plates-arrange") |> render_click()
    [job] = plates_jobs(ctx.project)
    message = ~s(plugin_run {"plugin":"print_extras","params":{"clear":true}})
    Jobs.update(job.id, status: :error, message: message)

    assert has_element?(view, "#plates-failed", "Could not lay out the plates. Try again.")
    assert has_element?(view, "#plates-retry", "Try again")
    assert has_element?(view, "#plates-undo", "Undo Arrange")
    refute_print_internals(view)
    assert Enum.find(Jobs.list(ctx.project.id), &(&1.id == job.id)).message == message
  end

  @tag :openscad
  @tag spec: "clay.print_flow.errors"
  test "laser-only content explains the physical refusal without agent tool instructions", ctx do
    printable(ctx.project)

    File.write!(
      Path.join(ctx.project.dir, "zt_print.scad"),
      "include <.clay/clay.scad>\nclay_cut() square(10);"
    )

    scene = Clay.Scene.load(ctx.project)
    [part] = scene.objects

    assert :ok =
             Clay.Scene.save(ctx.project, %{
               scene
               | objects: [%{part | print: nil, laser: %{"material" => "basswood_3"}}]
             })

    assert {:error, "nothing to print: every part is laser cut, so export_laser makes its files"} =
             Plates.run(ctx.project)

    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    Oban.drain_queue(queue: :pipeline)
    assert has_element?(view, "#plates-failed", "Every part is laser cut.")
    refute_print_internals(view)
    refute has_element?(view, "#print-download[href]")
  end

  @tag spec: "clay.print_flow.cancel"
  test "cancel disarms delivery and retry retains the job source", ctx do
    PlatesFixture.cache!(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    view |> element("#print-download") |> render_click()
    view |> element("#print-cancel") |> render_click()
    assert has_element?(view, "#export-failed", "cancelled")
    refute has_element?(view, "#print-download", "armed")
    view |> element("#export-body [phx-click=export_again]") |> render_click()

    assert [%{id: cancelled}, %{id: retry}] =
             Enum.filter(Jobs.list(ctx.project.id), &(&1.kind == "export"))

    assert cancelled != retry
    assert Clay.Export.PrintJob.source(retry) == "main"
  end

  @tag spec: "clay.print_flow.errors"
  test "empty content shows a physical refusal and never offers a fake package", ctx do
    Clay.Scene.save(ctx.project, %Clay.Scene{})
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    Oban.drain_queue(queue: :pipeline)
    assert has_element?(view, "#print-delivery-card #plates-failed", "no parts")
    assert has_element?(view, "#export-body[data-state=error] #print-download[disabled]")
    refute has_element?(view, "#print-download[href]")
  end

  @tag :openscad
  @tag spec: "clay.print_flow.errors"
  test "an operational slicer error keeps scoped STL recovery and retry", ctx do
    printable(ctx.project)
    assert {:ok, _} = Plates.run(ctx.project)
    Application.put_env(:clay, :bambu_cli, "/missing/Bambu")
    PlatesFixture.cache!(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    Oban.drain_queue(queue: :exports)
    assert has_element?(view, "#print-delivery-card #export-failed")
    assert has_element?(view, "#export-body a[href$='box.stl']")
    refute has_element?(view, "#print-download[href]")
    assert has_element?(view, "#export-failed button", "Try again")
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: "clay.print_flow.errors"
  test "a failed slicing subprocess warns and keeps the written 3MF downloadable", ctx do
    cli = Clay.Export.cli()
    printable(ctx.project)

    # Keep the real exporter and hooks, replacing only the external CLI boundary.
    wrapper = Path.join(ctx.project.dir, "failing-slicer")
    File.write!(wrapper <> ".fail", "")

    File.write!(wrapper, """
    #!/bin/sh
    if [ "$1" = "--slice" ] && [ -f "#{wrapper}.fail" ]; then
      exec /usr/bin/false
    fi
    exec "#{cli}" "$@"
    """)

    File.chmod!(wrapper, 0o755)
    Application.put_env(:clay, :bambu_cli, wrapper)
    assert {:ok, _} = Plates.run(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    view |> element("#print-download") |> render_click()
    assert has_element?(view, "#print-download", "armed")
    assert %{success: 1} = Oban.drain_queue(queue: :exports)

    report = Clay.Export.last(ctx.project)
    assert report["sliced"] == false
    assert File.regular?(Path.join(ctx.project.dir, report["file"]))

    assert Enum.any?(
             report["issues"],
             &(&1["code"] == "slice_failed" && &1["severity"] == "warning")
           )

    assert_push_event(view, "print:deliver", %{package: delivered_id})
    assert delivered_id == report["export_id"]
    assert has_element?(view, "#export-body[data-state=ready]")
    assert has_element?(view, "#print-slice-warning")
    assert has_element?(view, "#print-slice-warning button", "Try again")
    assert has_element?(view, "#print-download[href*='#{report["export_id"]}']")
    assert has_element?(view, "#export-body", "Bambu Studio slices this file when you open it")

    view |> element("#print-parts") |> render_click()
    stl = hd(hd(report["plates"])["objects"])["stl"]
    url = Clay.Downloads.file_url(ctx.project, stl)
    assert has_element?(view, "#print-parts-page a[href='#{url}']")
    assert response(get(ctx.conn, url), 200) == File.read!(Path.join(ctx.project.dir, stl))
    view |> element("#print-back") |> render_click()

    # A report loaded without its job must still keep Download enabled and show the warning.
    document =
      render_component(ClayWeb.ExportComponents,
        id: "retained-file",
        report: report,
        project: ctx.project,
        jobs: []
      )
      |> LazyHTML.from_fragment()

    assert document
           |> LazyHTML.query("#export-body[data-state=ready] #print-slice-warning")
           |> Enum.any?()

    assert document |> LazyHTML.query("#print-download[href]") |> Enum.any?()

    File.rm!(wrapper <> ".fail")
    view |> element("#print-slice-warning button", "Try again") |> render_click()
    view |> element("#print-download") |> render_click()
    assert %{success: 1} = Oban.drain_queue(queue: :exports)
    assert_push_event(view, "print:deliver", %{package: package})

    assert {:ok, %{"sliced" => true, "predecessor" => predecessor}} =
             Clay.Export.get(ctx.project, package)

    assert predecessor == report["export_id"]
    assert has_element?(view, "#export-body[data-state=ready]")
  end

  @tag :openscad
  @tag :bambu_fixture
  @tag spec: "clay.print_flow.errors"
  test "cold Main missing presets retain recovery and plain Talk diagnostics", ctx do
    cli = Clay.Export.cli()
    printable(ctx.project)
    Application.put_env(:clay, :bambu_cli, cli)
    profiles = Application.get_env(:clay, :bambu_profiles_root)
    on_exit(fn -> Application.put_env(:clay, :bambu_profiles_root, profiles) end)
    Application.put_env(:clay, :bambu_profiles_root, "/missing/layout-presets")
    assert Plates.last(ctx.project) == nil
    assert Clay.Export.last(ctx.project) == nil

    {:ok, view, _} = live(ctx.conn, ~p"/p/zt_print?tab=print")
    Oban.drain_queue(queue: :pipeline)
    render(view)
    Oban.drain_queue(queue: :exports)
    assert has_element?(view, "#export-failed button", "Try again")
    assert has_element?(view, "#print-delivery-card #export-failed")
    assert has_element?(view, "#export-body a[href*='recovery/box.stl']")
    refute has_element?(view, "#print-download[href]")
    refute has_element?(view, "#plates-failed")
    refute has_element?(view, "#print-without-extras")
    refute has_element?(view, "#plates-progress")
    refute_print_internals(view)
    failed = Enum.find(Jobs.list(ctx.project.id), &(&1.kind == "export"))
    report = ClayWeb.Project.Live.Printing.job_report(ctx.project, "main", failed.id)
    assert report["scope"] == "full"
    assert report["source"] == "main"
    url = Clay.Downloads.file_url(ctx.project, report["recovery"]["box"])
    assert has_element?(view, "#print a[href='#{url}']")

    assert response(get(ctx.conn, url), 200) ==
             File.read!(Clay.Assembly.stl_path(ctx.project, "box"))

    assert [%{status: :error} = job] = plates_jobs(ctx.project)
    assert job.message =~ "/missing/layout-presets"
    assert job.message =~ "set config :clay, :bambu_profiles_root"

    view |> element("#print-done") |> render_click()
    view |> element("#tab-chat") |> render_click()
    assert has_element?(view, "#job-#{job.id} button[aria-controls='job-#{job.id}-why']", "Why?")
    assert has_element?(view, "#job-#{job.id}-why", "Open Print for recovery and retry")
    refute has_element?(view, "#job-#{job.id}-why", "/missing/layout-presets")
    refute has_element?(view, "#job-#{job.id}-why", "bambu_profiles_root")
    assert Enum.find(Jobs.list(ctx.project.id), &(&1.id == job.id)).message == job.message
    assert {:error, diagnostic} = Plates.run(ctx.project)
    assert diagnostic == job.message

    result =
      Clay.ExportFixtures.run_export(ctx.project, fn ->
        Clay.MCP.Tools.Export.run("export_print", %{"slice" => false}, ctx.project)
      end)

    assert result.isError
    assert Enum.map_join(result.content, & &1.text) =~ diagnostic
  end

  defp plates_jobs(project), do: Enum.filter(Jobs.list(project.id), &(&1.kind == "plates"))

  test "Print opens Print mode, which lays the plates out on the printer's bed first", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/zt_print")
    view |> element("#print-button") |> render_click()

    assert has_element?(view, "#print")
    assert has_element?(view, "#print-done", "Done")
    refute has_element?(view, ".shell-tabs")
    # The print file lives under the plates now.
    assert has_element?(view, "#print #export-body")

    assert_push_event(view, "viewer:plates", %{
      "on" => true,
      "busy" => true,
      "bed" => %{"size" => [256, 256]}
    })

    assert [%{status: :running} = job] = plates_jobs(project)
    assert_patch(view, ~p"/p/#{project.id}?tab=print")
    # The canvas and the panel show the layout, so the activity pill doesn't.
    refute has_element?(view, "#job-#{job.id}")
  end

  @tag spec: "clay.print_export.layout_before_export"
  test "layout shows its stage without the empty export state or a second export", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    [job] = plates_jobs(project)
    Jobs.update(job.id, stage: "Rendering base")
    assert has_element?(view, "#plates-progress .k-row-sub", "Rendering base")
    assert has_element?(view, "#print-files-next", "Print files come next")

    for {stage, label} <- [
          {"rendering parts", "Render"},
          {"orienting parts", "Orient"},
          {"oriented base", "Orient"},
          {"laying out plates", "Lay out"}
        ] do
      Jobs.update(job.id, stage: stage)
      assert has_element?(view, "#print-stages li[aria-current=step]", label)
    end

    refute has_element?(view, "#export-empty")
    refute has_element?(view, "#export-make")

    # Layout is still running, so there is no retry button. Fake a stale retry.
    view |> with_target("#export-body") |> render_click("export_again", %{})
    refute Enum.any?(Jobs.list(project.id), &(&1.kind == "export"))
    assert [%{id: id}] = plates_jobs(project)
    assert id == job.id
  end

  test "the page's first, unconnected render starts no layout", %{conn: conn, project: project} do
    assert conn |> get(~p"/p/zt_print?tab=print") |> html_response(200) =~ ~s(id="print")
    assert plates_jobs(project) == []
  end

  test "laid out plates show at once; a plate tapped is the one in view", %{
    conn: conn,
    project: project
  } do
    PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")

    assert_push_event(view, "viewer:plates", %{
      "on" => true,
      "busy" => false,
      "plate" => 1,
      "plates" => [_, _],
      "parts" => %{"base" => _}
    })

    assert has_element?(view, "#print-plate-1[aria-current=true]", "Base, Lid")
    assert has_element?(view, "#print-plate-2", "Pin")
    assert has_element?(view, "#plates-who", "Arranged by Clay")
    assert plates_jobs(project) == []

    view |> element("#print-plate-2") |> render_click()
    assert_push_event(view, "viewer:plates", %{"plate" => 2})
    assert has_element?(view, "#print-plate-2[aria-current=true]")

    # The viewer shows a plate tapped there already.
    render_hook(view, "plates_pick", %{"n" => 1, "viewer" => true})
    refute_push_event(view, "viewer:plates", %{})
    assert has_element?(view, "#print-plate-1[aria-current=true]")
  end

  test "a part dropped somewhere else keeps the arrangement as the user's", %{
    conn: conn,
    project: project
  } do
    PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")

    assert_push_event(view, "viewer:plates", %{"plates" => [_, _]})

    render_hook(view, "plates_place", %{
      "id" => "lid",
      "plate" => 2,
      "at" => [60, 70],
      "turn_z" => 15
    })

    # The viewer already shows the drop, so nothing echoes it back.
    refute_push_event(view, "viewer:plates", %{})
    assert has_element?(view, "#print-plate-2[aria-current=true]", "Pin, Lid")
    assert has_element?(view, "#plates-who", "Arranged by you")

    assert %{"plates" => [_, %{"objects" => [_, %{"id" => "lid", "turn_z" => 15.0}]}]} =
             Plates.custom(project, "x1c")
  end

  test "Arrange gives the plates back to Clay, and Undo puts the user's back", %{
    conn: conn,
    project: project
  } do
    layout = PlatesFixture.cache!(project)
    {:ok, _} = Plates.place(project, layout, "lid", 2, [60, 70], 0)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#plates-who", "Arranged by you")

    view |> element("#plates-arrange") |> render_click()
    assert Plates.custom(project, "x1c") == nil
    [job] = plates_jobs(project)

    # The layout job finishes with Clay's plates.
    PlatesFixture.cache!(project)
    Jobs.update(job.id, status: :done, stage: "done")
    assert has_element?(view, "#toast-undo")
    assert has_element?(view, "#plates-who", "Arranged by Clay")

    view |> element("#toast-undo") |> render_click()

    assert %{"plates" => [_, %{"objects" => [_, %{"id" => "lid"}]}]} =
             Plates.custom(project, "x1c")
  end

  test "Arrange's Undo goes with its toast, and stays beside a failure", %{
    conn: conn,
    project: project
  } do
    layout = PlatesFixture.cache!(project)
    {:ok, _} = Plates.place(project, layout, "lid", 2, [60, 70], 0)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")

    view |> element("#plates-arrange") |> render_click()
    [job] = plates_jobs(project)
    Jobs.update(job.id, status: :error, message: "the parts don't render")

    assert has_element?(view, "#plates-failed", "The parts don't render")
    view |> element("#plates-retry") |> render_click()
    [_, retry] = plates_jobs(project)

    PlatesFixture.cache!(project)
    Jobs.update(retry.id, status: :done, stage: "done")
    assert has_element?(view, "#toast-undo")

    # Laid out again, Clay's plates have no Undo of their own.
    view |> element("#toast button[aria-label=Dismiss]") |> render_click()
    view |> element("#plates-arrange") |> render_click()
    [_, _, again] = plates_jobs(project)
    Jobs.update(again.id, status: :done, stage: "done")
    refute has_element?(view, "#toast-undo")
  end

  test "a failed Arrange offers its Undo in the failure", %{conn: conn, project: project} do
    layout = PlatesFixture.cache!(project)
    {:ok, _} = Plates.place(project, layout, "lid", 2, [60, 70], 0)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")

    view |> element("#plates-arrange") |> render_click()
    [job] = plates_jobs(project)
    Jobs.update(job.id, status: :error, message: "no plate layout: enoent")

    view |> element("#plates-undo") |> render_click()
    assert %{"plates" => [_, _]} = Plates.custom(project, "x1c")
  end

  test "a drop on plates laid out before the scene changed lays them out again", %{
    conn: conn,
    project: project
  } do
    PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    File.write!(Path.join(project.dir, ".clay/scene.json"), ~s({"objects": []}))

    render_hook(view, "plates_place", %{
      "id" => "lid",
      "plate" => 2,
      "at" => [60, 70],
      "turn_z" => 0
    })

    assert has_element?(view, "#toast", "The parts changed")
    assert [%{status: :running}] = plates_jobs(project)
    refute File.exists?(Plates.custom_path(project))
  end

  test "a drop while the plates are laid out is put back", %{conn: conn, project: project} do
    layout = PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert_push_event(view, "viewer:plates", %{"busy" => false})
    # A successful layout has no retry button. Exercise a stale retry event.
    render_click(view, "plates_retry")
    assert_push_event(view, "viewer:plates", %{"busy" => true})

    render_hook(view, "plates_place", %{
      "id" => "lid",
      "plate" => 2,
      "at" => [60, 70],
      "turn_z" => 0
    })

    assert_push_event(view, "viewer:plates", %{"busy" => true, "plates" => plates})
    assert plates == layout["plates"]
    refute File.exists?(Plates.custom_path(project))
  end

  test "a layout that finished stale is followed up once", %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    [job] = plates_jobs(project)

    # The scene changed while it ran: the plates show, and a fresh run follows.
    stale = PlatesFixture.layout(project)
    File.write!(Path.join(project.dir, ".clay/scene.json"), ~s({"objects": []}))
    PlatesFixture.cache!(project, stale)
    Jobs.update(job.id, status: :done, stage: "done")
    _ = render(view)

    [_, follow] = plates_jobs(project)
    assert follow.status == :running

    # The follow-up missed too: its plates show, and nothing follows it.
    Jobs.update(follow.id, status: :done, stage: "done")
    assert has_element?(view, "#print-plate-1")
    assert length(plates_jobs(project)) == 2
  end

  test "the agent's arrangement shows in Print mode", %{conn: conn, project: project} do
    PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert plates_jobs(project) == []

    File.write!(
      Path.join(project.dir, ".clay/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" =>
          for id <- ~w(base lid pin) do
            %{
              "id" => id,
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "zt_print.scad"}
            }
          end
      })
    )

    :ok = Plates.put_custom(project, "x1c", [[%{"id" => "lid", "at" => [40, 50]}]])
    _ = :sys.get_state(view.pid)
    assert [%{status: :running}] = plates_jobs(project)
  end

  test "a drop makes the print file out of date", %{conn: conn, project: project} do
    PlatesFixture.cache!(project)
    File.mkdir_p!(Path.join(project.dir, "export"))

    File.write!(
      Path.join(project.dir, "export/report.json"),
      Jason.encode!(%{
        "file" => "export/zt_print.3mf",
        "input_hash" => Clay.Export.input_hash(project, nil, "x1c"),
        "printer_id" => "x1c",
        "plates" => [%{"n" => 1, "time_s" => 3600}, %{"n" => 2, "time_s" => 600}],
        "issues" => []
      })
    )

    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#print-plate-1", "1 h 00 min")
    refute has_element?(view, "#print-ready", "Out of date")

    render_hook(view, "plates_place", %{
      "id" => "lid",
      "plate" => 2,
      "at" => [60, 70],
      "turn_z" => 0
    })

    assert has_element?(view, "#print-stale-notice")
    assert has_element?(view, "#print-reslice", "Slice latest")
    refute has_element?(view, "#print-plate-1", "1 h 00 min")
  end

  test "Quick download escape hatch exposes 1-click unsliced 3MF, STLs ZIP and individual STLs",
       %{conn: conn, project: project} do
    stl_path = Clay.Assembly.stl_path(project, "box")
    File.mkdir_p!(Path.dirname(stl_path))
    File.write!(stl_path, "solid box\nendsolid box\n")
    File.write!(Path.join(project.dir, ".clay/out/model.stl"), "solid box\nendsolid box\n")

    Clay.Scene.save(
      project,
      Clay.Scene.from_map(%{
        "objects" => [
          %{
            "id" => "box",
            "name" => "Box",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "zt_print.scad"}
          }
        ]
      })
    )

    PlatesFixture.cache!(project)

    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#print-quick-download #print-quick-3mf")

    assert has_element?(
             view,
             "#print-quick-download #print-quick-stls-zip[href='/files/#{project.id}/stls.zip'][download]"
           )

    assert has_element?(view, "#print-quick-stls #print-quick-stl-box[download]")
    assert has_element?(view, "#project-menu #menu-quick-3mf")

    assert has_element?(
             view,
             "#project-menu #menu-stls-zip[href='/files/#{project.id}/stls.zip'][download]"
           )
  end

  test "a read-only account sees the plates without Arrange, and a drop is put back", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    PlatesFixture.cache!(project)
    now = DateTime.utc_now()

    {:ok, _} =
      Clay.Usage.configure_account(
        scope.tenant_id,
        :trial,
        DateTime.add(now, -100, :second),
        DateTime.add(now, -10, :second)
      )

    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")

    assert_push_event(view, "viewer:plates", %{"read_only" => true})
    refute has_element?(view, "#plates-arrange")
    assert has_element?(view, "#print-printer-picker[disabled]")

    render_hook(view, "plates_place", %{
      "id" => "lid",
      "plate" => 2,
      "at" => [60, 70],
      "turn_z" => 0
    })

    assert_push_event(view, "viewer:plates", %{"plates" => [_, _]})
    refute File.exists?(Plates.custom_path(project))
  end

  test "parts the planner moved and prime-tower warnings are named in the panel", %{
    conn: conn,
    project: project
  } do
    project
    |> PlatesFixture.layout()
    |> put_in(["plates", Access.at(1), "moved"], [%{"id" => "pin", "reason" => "excluded"}])
    |> then(&PlatesFixture.cache!(project, &1))

    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#plates-moved", "Pin was in the printer's no-go corner")
    refute has_element?(view, "#plates-tower")

    project
    |> PlatesFixture.layout()
    |> Map.put("issues", [
      %{
        "code" => "tower_blocked",
        "severity" => "warning",
        "message" =>
          "plate 1 (Base, Lid) prints in several colours, and no corner of the bed is clear for its prime tower."
      }
    ])
    |> then(&PlatesFixture.cache!(project, &1))

    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#plates-tower", "Plate 1 (Base, Lid) prints in several colours")
  end

  @tag spec: "clay.print_flow.too_big"
  test "a part too big for the bed says so in Print until dismissed, and again once it changes",
       %{conn: conn, project: project} do
    too_big = fn width ->
      project
      |> PlatesFixture.layout()
      |> Map.put("issues", [
        %{
          "code" => "bed_overflow",
          "severity" => "warning",
          "objects" => ["base"],
          "message" =>
            "base is #{width} x 40 mm: it doesn't fit the X1C's usable 244 x 244 mm bed at any turn. Split it. Centred on its own plate so you can scale or cut it in Bambu Studio."
        }
      ])
      |> then(&PlatesFixture.cache!(project, &1))
    end

    too_big.(300)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#plates-overflow", "Base is 300 x 40 mm")

    view |> element("#plates-overflow-dismiss") |> render_click()
    refute has_element?(view, "#plates-overflow")

    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#plates-arrange")
    refute has_element?(view, "#plates-overflow")

    too_big.(320)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")
    assert has_element?(view, "#plates-overflow", "Base is 320 x 40 mm")
  end

  test "the printer picker switches the account's printer and lays out for it", %{
    conn: conn,
    project: project,
    scope: scope
  } do
    PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=print")

    view |> form("#print-printer", %{"printer" => "a1mini"}) |> render_change()

    assert Settings.default_printer(scope) == "a1mini"
    assert [%{status: :running}] = plates_jobs(project)
    # The X1C's plates stay while the A1 mini's are laid out, so it changes once.
    assert_push_event(view, "viewer:plates", %{"busy" => true, "bed" => %{"size" => [256, 256]}})
  end

  test "Done goes back to the tab Print was opened from", %{conn: conn, project: project} do
    PlatesFixture.cache!(project)
    {:ok, view, _} = live(conn, ~p"/p/zt_print?tab=objects")
    view |> element("#print-button") |> render_click()
    assert has_element?(view, "#print")

    view |> element("#print-done") |> render_click()

    assert_push_event(view, "viewer:plates", %{on: false})
    refute has_element?(view, "#print")
    assert has_element?(view, ".shell-tabs")
    assert_patch(view, ~p"/p/#{project.id}?tab=objects")
  end
end
