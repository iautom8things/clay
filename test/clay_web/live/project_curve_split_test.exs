defmodule ClayWeb.ProjectCurveSplitTest do
  # The Curve split panel (docs/DESIGN.md 7.7, split-DESIGN 8.2): the workspace is app
  # config, so these tests can't run alongside others that swap it.
  # shared: application config hosted, plugins_dir, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Projects, Scene}

  @moduletag timeout: to_timeout(minute: 4)

  @sha String.duplicate("c", 64)
  @head [0, 0, 30]

  # Two spheres, unioned by manifold3d: a head on a body at a neck crease.
  @snowman """
  import sys
  import manifold3d as mf, numpy as np, trimesh
  body = mf.Manifold.sphere(10, 48).translate([0, 0, 10])
  head = mf.Manifold.sphere(6, 48).translate([0, 0, 24])
  m = (body + head).to_mesh()
  t = trimesh.Trimesh(np.asarray(m.vert_properties)[:, :3], np.asarray(m.tri_verts), process=False)
  t.export(sys.argv[1])
  """

  setup_all do
    plugins =
      Path.join(
        System.tmp_dir!(),
        "clay_project_curve_split_plugins_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(plugins)
    fixtures = Application.fetch_env!(:clay, :plugins_dir)

    for dir <- File.ls!(fixtures),
        do: File.ln_s!(Path.join(fixtures, dir), Path.join(plugins, dir))

    File.ln_s!(Path.expand("plugins/curve_split"), Path.join(plugins, "curve_split"))
    Application.put_env(:clay, :plugins_dir, plugins)
    Clay.Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, fixtures)
      Clay.Plugins.reload()
      File.rm_rf!(plugins)
    end)

    if System.find_executable("uv"), do: snowman_fixture(), else: %{snowman: nil}
  end

  defp snowman_fixture do
    tmp = Path.join(System.tmp_dir!(), "clay-snowman-#{Ecto.UUID.generate()}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    py = Application.fetch_env!(:clay, :py_project)
    src = Path.join(tmp, "snow.stl")

    {_, 0} =
      System.cmd(
        "uv",
        [
          "run",
          "--offline",
          "--frozen",
          "--quiet",
          "--project",
          py,
          "python",
          "-c",
          @snowman,
          src
        ],
        stderr_to_stdout: true
      )

    %{snowman: src}
  end

  setup %{snowman: snowman} do
    Process.put(:snowman_fixture, snowman)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_project_curve_split_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    dir = Path.join(tmp, "zt_split")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_split.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "snow",
            "name" => "Snowman",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => "snow.stl"}
          }
        ]
      })
    )

    # A manifest, so mounting doesn't start a render.
    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    %{project: Projects.get!("zt_split"), dir: dir}
  end

  # A rendered STL stand-in: the panel only needs one to open.
  defp rendered(project) do
    stl = Clay.Assembly.stl_path(project, "snow")
    File.mkdir_p!(Path.dirname(stl))
    File.write!(stl, [String.duplicate(" ", 80), <<12::little-32>>, String.duplicate(<<0>>, 600)])
  end

  # The snowman for real: as the mesh source, and as its render.
  defp snowman(project, dir) do
    src = Path.join(dir, "snow.stl")
    File.cp!(Process.get(:snowman_fixture), src)

    stl = Clay.Assembly.stl_path(project, "snow")
    File.mkdir_p!(Path.dirname(stl))
    File.cp!(src, stl)
  end

  defp mark(view, seeds, piece \\ %{"count" => 1100, "size" => [12, 12, 10.7], "share" => 0.25}) do
    render_hook(view, "viewer:curve_split_mark", %{
      "object" => "snow",
      "method" => "tap",
      "seeds" => seeds,
      "piece" => piece
    })
  end

  test "opens from the part's menu on step 1; the viewer's taps make Continue ready", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split?tab=objects&sel=snow")

    view |> element("#curve-split-open") |> render_click()
    assert has_element?(view, "#curve-split-panel[data-object=snow][data-step=mark]")
    assert has_element?(view, "#curve-split-steps-1[aria-current=step]")
    assert has_element?(view, "#curve-split-continue[disabled]")
    refute has_element?(view, ".shell-tabs")

    assert_push_event(view, "viewer:curve_split", %{
      on: true,
      object: "snow",
      step: "mark",
      method: "tap",
      sign: "take",
      seeds: [],
      curve: [],
      preview: nil,
      fresh: false,
      busy: false
    })

    mark(view, [%{"at" => @head, "face" => 12, "area_mm2" => 410.0, "stl_sha256" => @sha}])
    assert_reply(view, %{ok: true})
    refute has_element?(view, "#curve-split-continue[disabled]")
    assert has_element?(view, "#curve-split-piece", "12 × 12 × 11 mm · 25% of Snowman")
    assert has_element?(view, "#curve-split-free")
    assert has_element?(view, "#curve-split-taps", "1 tap to take off")

    # Marks the viewer owns don't come back to it.
    view
    |> element("#curve-split-form")
    |> render_change(%{"_target" => ["sign"], "sign" => "keep"})

    assert_push_event(view, "viewer:curve_split", %{sign: "keep", seeds: nil, curve: nil})

    mark(view, [%{"at" => [1, 2]}])
    assert_reply(view, %{error: "seeds[0] needs at" <> _})

    render_hook(view, "viewer:curve_split_mark", %{"object" => "other", "seeds" => []})
    assert_reply(view, %{error: "Curve split isn't open on that part."})

    # Smaller, Bigger, Undo and Clear run once in the viewer.
    view |> element("#curve-split-bigger") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{command: %{name: "bigger", n: n}})
    view |> element("#curve-split-taps-undo") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{command: %{name: "undo", n: m}})
    assert m != n

    view |> element("#curve-split-close") |> render_click()
    refute has_element?(view, "#curve-split-panel")
    assert_push_event(view, "viewer:curve_split", %{on: false})
    assert has_element?(view, ".shell-tabs")
  end

  test "drawing: the curve closes in the viewer, and seams still attached are said", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_hook(view, "curve_split_open", %{"object" => "snow"})

    view
    |> element("#curve-split-form")
    |> render_change(%{"_target" => ["method"], "method" => "draw"})

    assert_push_event(view, "viewer:curve_split", %{method: "draw", snap: true})
    assert has_element?(view, "#curve-split-curve", "Click on the model to start")
    assert has_element?(view, "#curve-split-snap")

    loop = [[-5, 0, 19], [0, 5, 19], [5, 0, 19], [0, -5, 19]]

    render_hook(view, "viewer:curve_split_mark", %{
      "object" => "snow",
      "method" => "draw",
      "curve" => [],
      "drawing" => 4,
      "closed" => false
    })

    assert has_element?(view, "#curve-split-curve", "Click the first point to close it")
    assert has_element?(view, "#curve-split-points", "4 points")
    assert has_element?(view, "#curve-split-close-curve")
    assert has_element?(view, "#curve-split-continue[disabled]")
    view |> element("#curve-split-close-curve") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{command: %{name: "close"}})

    render_hook(view, "viewer:curve_split_mark", %{
      "object" => "snow",
      "method" => "draw",
      "curve" => [loop],
      "closed" => true,
      "attached" => 2
    })

    assert has_element?(view, "#curve-split-attached", "Still attached in 2 places")
    refute has_element?(view, "#curve-split-continue[disabled]")
    view |> element("#curve-split-show-attached") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{command: %{name: "show_attached"}})

    view
    |> element("#curve-split-form")
    |> render_change(%{"_target" => ["snap"], "snap" => "false"})

    assert_push_event(view, "viewer:curve_split", %{snap: false})
  end

  test "the agent's show_user opens it with the piece it proposes; false closes it", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    call = &Clay.MCP.Tools.call("show_user", %{"curve_split" => &1}, "zt_split")
    text = fn %{content: [%{text: text} | _]} -> text end

    # The page's own checks, made before the agent is told it opened.
    assert text.(call.(%{"object" => "snow"})) =~ "Snowman hasn't rendered yet"
    rendered(project)

    assert text.(
             Clay.MCP.Tools.call(
               "show_user",
               %{"curve_split" => %{"object" => "snow"}, "texture" => %{"object" => "snow"}},
               "zt_split"
             )
           ) =~ "Open one panel at a time, not texture and curve_split."

    assert text.(call.(%{"object" => "ghost"})) =~
             "curve_split.object must be a part. Parts: snow"

    assert %{isError: true} =
             bad = call.(%{"object" => "snow", "params" => %{"fill" => "swirl"}})

    assert text.(bad) =~ "curve_split.params:"

    result = call.(%{"object" => "snow", "params" => %{"fill" => "planar", "taper" => 15}})
    assert %{isError: false} = result
    assert text.(result) =~ "Curve split open on snow, not cut yet"
    assert has_element?(view, "#curve-split-panel[data-step=mark]")
    assert_push_event(view, "viewer:curve_split", %{on: true, object: "snow", busy: false})

    assert text.(call.(false)) =~ "Curve split closed"
    refute has_element?(view, "#curve-split-panel")
    assert_push_event(view, "viewer:curve_split", %{on: false})

    # With seeds, as the manifest casts them, the marks are placed and the viewer is told
    # to continue once it has them on its render.
    params = %{"seeds" => [%{"at" => ["0", "0", "30"]}], "height" => "5"}
    assert %{isError: false} = call.(%{"object" => "snow", "params" => params})
    render(view)

    assert_push_event(view, "viewer:curve_split", %{
      seeds: [%{"at" => @head, "keep" => false}],
      params: %{height: 5},
      command: %{name: "continue"},
      busy: false
    })

    # Continue starts Generating; Cancel before its job starts is quiet.
    view |> element("#curve-split-continue") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{seeds: nil, busy: true})
    assert has_element?(view, "#curve-split-busy", "Generating curve")
    assert has_element?(view, "#curve-split-cancel")
    view |> element("#curve-split-cancel") |> render_click()
    refute has_element?(view, "#curve-split-busy")
    render_async(view)
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#curve-split-error")

    # Sent straight to the page: the proposal's pushes follow the ack.
    ref = make_ref()
    curve = [[[-5, 0, 19], [0, 5, 19], [5, 0, 19]]]

    send(
      view.pid,
      {:show_user, %{"curve_split" => %{"object" => "snow", "params" => %{"curve" => curve}}},
       self(), ref}
    )

    assert_receive {:shown, ^ref}
    render(view)

    assert_push_event(view, "viewer:curve_split", %{
      method: "draw",
      curve: ^curve,
      command: %{name: "continue"}
    })
  end

  test "the Plugins sheet's curve split row opens it; Texture and Curve split take turns", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split?sheet=plugins&sel=snow")
    render_async(view)

    view |> element("#plugin-curve_split") |> render_click()
    assert has_element?(view, "#curve-split-panel")

    view |> element("#command-texture") |> render_click()
    assert has_element?(view, "#texture-panel")
    refute has_element?(view, "#curve-split-panel")
    assert_push_event(view, "viewer:curve_split", %{on: false})

    view |> element("#menu-plugins") |> render_click()
    render_async(view)
    view |> element("#plugin-curve_split") |> render_click()
    assert has_element?(view, "#curve-split-panel")
    refute has_element?(view, "#texture-panel")
  end

  test "why Generating couldn't run stays in the panel", %{conn: conn, project: project} do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_hook(view, "curve_split_open", %{"object" => "snow"})
    mark(view, [%{"at" => @head}])
    File.rm!(Clay.Assembly.stl_path(project, "snow"))

    view |> element("#curve-split-continue") |> render_click()
    render_async(view)
    assert has_element?(view, "#curve-split-error", "Snowman hasn't rendered yet")
    refute has_element?(view, "#curve-split-busy")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "zero-thickness single-face selection is caught before Python and Error.NotManifold is humanized",
       %{conn: conn, project: project} do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_hook(view, "curve_split_open", %{"object" => "snow"})

    # A single flat side face has zero thickness along one axis (40 × 0.0 × 40 mm).
    mark(view, [%{"at" => @head}], %{
      "count" => 2,
      "size" => [40.0, 0.0, 40.0],
      "share" => 0.17
    })

    refute has_element?(view, "#curve-split-free")
    assert has_element?(view, "#curve-split-flat", "real thickness")

    view |> element("#curve-split-continue") |> render_click()
    refute has_element?(view, "#curve-split-busy")
    refute has_element?(view, "#curve-split-free")
    assert has_element?(view, "#curve-split-error", "Select more faces or switch to Draw a curve")

    assert Clay.CurveSplit.humanize_error("ValueError: not a closed solid: Error.NotManifold") ==
             Clay.CurveSplit.flat_piece_error()

    # Exercise Preview.run/4 against a missing STL so Ancora binds preview.ex to this requirement.
    File.rm!(Clay.Assembly.stl_path(project, "snow"))

    assert {:error, msg} =
             Clay.CurveSplit.Preview.run(project, "snow", %{"seeds" => [%{"at" => @head}]},
               name: "Snowman"
             )

    assert msg =~ "hasn't rendered yet"
  end

  test "a part that hasn't rendered can't open it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_hook(view, "curve_split_open", %{"object" => "snow"})
    refute has_element?(view, "#curve-split-panel")
    assert render(view) =~ "hasn&#39;t rendered yet"
  end

  @tag :openscad
  test "Continue generates, step 2 adjusts the plug, Start cut splits with Undo", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    snowman(project, dir)
    File.rm!(Path.join(dir, ".clay/out/scene.json"))
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_async(view, 60_000)

    render_hook(view, "curve_split_open", %{"object" => "snow"})
    mark(view, [%{"at" => @head}])

    view |> element("#curve-split-continue") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{busy: true, step: "mark"})
    assert has_element?(view, "#curve-split-busy", "Generating curve")
    drain()
    render_async(view, 60_000)

    assert_push_event(view, "viewer:curve_split", %{
      step: "surface",
      busy: false,
      preview: %{base: "/files/" <> _ = base, result: %{"ok" => true, "key" => key}},
      params: %{fill: "bulge", stop: stop, height: height}
    })

    assert base =~ "/.clay/out/curve_split/snow/#{key}/"
    assert is_integer(stop) and height >= 2
    assert has_element?(view, "#curve-split-steps-2[aria-current=step]")
    assert has_element?(view, "#curve-split-back", "Edit split line")
    assert has_element?(view, "#curve-split-fill")
    assert has_element?(view, "#curve-split-height")
    assert has_element?(view, "#curve-split-area")
    assert has_element?(view, "#curve-split-checks")
    assert has_element?(view, "#curve-split-summary", "Plug ")
    refute has_element?(view, "#curve-split-apply[disabled]")

    # Height moves the plug at once; reset gives auto's back.
    view
    |> element("#curve-split-form")
    |> render_change(%{"_target" => ["height"], "height" => "3"})

    assert_push_event(view, "viewer:curve_split", %{params: %{height: 3}})
    assert has_element?(view, "#curve-split-summary", "Plug 3.0 mm")
    view |> element("#curve-split-height-reset") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{params: %{height: ^height}})

    # The taper changes the stops: Generating runs again, then step 2 is ready again.
    view
    |> element("#curve-split-form")
    |> render_change(%{"_target" => ["taper"], "taper" => "12"})

    assert has_element?(view, "#curve-split-busy", "Updating the cut")
    assert has_element?(view, "#curve-split-apply[disabled]")
    drain()
    render_async(view, 60_000)
    refute has_element?(view, "#curve-split-busy")
    refute has_element?(view, "#curve-split-apply[disabled]")

    view |> element("#curve-split-apply") |> render_click()
    assert_push_event(view, "viewer:curve_split", %{step: "cut", busy: true})
    assert has_element?(view, "#curve-split-steps-3[aria-current=step]")
    drain()
    html = render_async(view, 120_000)

    assert html =~ "Split into 2 pieces"
    assert has_element?(view, "#toast-undo")
    refute has_element?(view, "#curve-split-panel")
    assert_push_event(view, "viewer:curve_split", %{on: false})

    project = Projects.get!("zt_split")
    [run] = Clay.Plugins.runs(project)
    assert %{"plugin" => "curve_split", "status" => "ok", "source" => "user"} = run

    assert %{"seeds" => [%{"at" => @head}], "taper" => 12, "fill" => "bulge"} =
             run["args"]["params"]

    [piece] = get_in(run, ["placed", "added"])
    assert_push_event(view, "viewer:select", %{id: ^piece})
    scene = Scene.load(project)
    assert %{role: "part"} = Scene.get(scene, piece)

    assert [%{"type" => "glue", "a" => ^piece, "b" => "snow"}] =
             Enum.map(scene.joints, &Map.take(&1, ~w(type a b)))
  end

  test "hosted, Generating starts no job", %{project: project} do
    rendered(project)
    hosted = Application.get_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)
    on_exit(fn -> Application.put_env(:clay, :hosted, hosted) end)

    assert {:error, "not available in hosted Clay"} =
             Clay.CurveSplit.Preview.run(project, "snow", %{"seeds" => [%{"at" => @head}]})

    Oban.Testing.refute_enqueued(repo: Clay.Repo, worker: Clay.Jobs.Worker)
  end

  # On step 2 the marks change only when the part renders again; and Start cut before the
  # viewer has re-sent them (a hidden tab) must not cut the new STL with the old plug.
  @tag :clay_py
  test "a part rendered again on step 2 is worked out again, not cut with the old plug", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    snowman(project, dir)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    surface(view)

    mark(view, [%{"at" => @head, "stl_sha256" => @sha}])
    assert has_element?(view, "#curve-split-busy", "Updating the cut")
    drain()
    render_async(view, 60_000)
    refute has_element?(view, "#curve-split-apply[disabled]")

    # The same mesh under another header: another render, the marks not yet re-sent.
    stl = Clay.Assembly.stl_path(project, "snow")
    <<_, rest::binary>> = File.read!(stl)
    File.write!(stl, ["x", rest])

    view |> element("#curve-split-apply") |> render_click()
    assert has_element?(view, "#curve-split-panel[data-step=surface]")
    assert has_element?(view, "#curve-split-busy", "Updating the cut")
    drain()
    render_async(view, 60_000)
    refute has_element?(view, "#curve-split-apply[disabled]")

    ref = make_ref()
    proposal = %{"curve_split" => %{"object" => "snow", "params" => %{"taper" => 12}}}
    send(view.pid, {:show_user, proposal, self(), ref})
    assert_receive {:shown, ^ref}
    assert has_element?(view, "#curve-split-busy", "Updating the cut")
    drain()
    render_async(view, 60_000)
    refute has_element?(view, "#curve-split-busy")
    refute has_element?(view, "#curve-split-apply[disabled]")
  end

  @tag :openscad
  test "Start cut's result leaves a panel opened meanwhile on another part alone", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    snowman(project, dir)
    lid = Clay.Assembly.stl_path(project, "lid")
    File.cp!(Clay.Assembly.stl_path(project, "snow"), lid)
    scene = Path.join(dir, ".clay/scene.json")
    objects = Jason.decode!(File.read!(scene))["objects"]

    part = %{
      "id" => "lid",
      "name" => "Lid",
      "role" => "part",
      "source" => %{"type" => "mesh", "file" => "snow.stl"}
    }

    File.write!(scene, Jason.encode!(%{"version" => 1, "objects" => objects ++ [part]}))

    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    surface(view)
    view |> element("#curve-split-apply") |> render_click()
    render_hook(view, "curve_split_open", %{"object" => "lid"})
    assert has_element?(view, "#curve-split-panel[data-object=lid]")

    drain()
    assert render_async(view, 120_000) =~ "Split into 2 pieces"
    assert has_element?(view, "#curve-split-panel[data-object=lid][data-step=mark]")
  end

  # Clay.CutPlan.Inspections: each open panel's inspection, Local only. Each check rehashes
  # what the plan observed (Clay.CutConnections.freshness/2), and so does Apply's read.
  @tag :clay_py
  @tag spec: "clay.cut_plans.owner_choice"
  test "Generating's real candidate registers, loads and is accepted, and the owner's Apply commits it",
       %{conn: conn, project: project, dir: dir, scope: scope} do
    snowman(project, dir)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    {registered, descriptor} = accepted!(view)

    # A mesh scene: the plan hashed all it saw, so nothing is left to the owner to judge.
    assert %{notices: [], synthetic: false} = registered
    # No client sends this legacy inspection event. Fake it to check the retained contract.
    render_hook(view, "curve_split_inspection", %{})
    assert_reply(view, %{state: %{accepted: true, exterior: true, notices: []}, refusal: nil})

    before = length(Clay.History.list(project))
    assert {:ok, run} = apply!(project, scope, descriptor)
    assert run["status"] == "ok" and run["mode"] == "apply"
    assert run["candidate"]["id"] == descriptor["id"]
    assert Enum.sort(Enum.map(Scene.load(project).objects, & &1.id)) == ~w(snow snow_2 snow_src)
    assert length(Clay.History.list(project)) == before + 2

    # The Apply's own scene change ended the inspection, so the same choice can't apply twice.
    # No client sends this legacy inspection event. Fake it to check the retained contract.
    render_hook(view, "curve_split_inspection", %{})
    assert_reply(view, %{state: %{accepted: false}})
  end

  test "a scene write elsewhere leaves Generating running; the agent's new proposal replaces it",
       %{conn: conn, project: project} do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_hook(view, "curve_split_open", %{"object" => "snow"})
    mark(view, [%{"at" => @head}])
    view |> element("#curve-split-continue") |> render_click()
    assert has_element?(view, "#curve-split-busy", "Generating curve")
    # No client sends this legacy inspection event. Fake it to check the retained contract.
    render_hook(view, "curve_split_inspection", %{})
    assert_reply(view, %{state: %{generation: generating}})

    # Another writer's scene change revokes the inspection, not the person's Generating.
    assert {:ok, :ok} = Scene.change(project, fn scene -> {:ok, scene, :ok} end)
    assert has_element?(view, "#curve-split-busy", "Generating curve")
    # No client sends this legacy inspection event. Fake it to check the retained contract.
    render_hook(view, "curve_split_inspection", %{})
    assert_reply(view, %{state: %{generation: revoked, registered: false}})
    assert revoked != generating

    # New marks are a new request, which replaces the one Generating had.
    ref = make_ref()
    params = %{"seeds" => [%{"at" => [0, 0, 10]}], "height" => 5}

    send(
      view.pid,
      {:show_user, %{"curve_split" => %{"object" => "snow", "params" => params}}, self(), ref}
    )

    assert_receive {:shown, ^ref}
    refute has_element?(view, "#curve-split-busy")
    # No client sends this legacy inspection event. Fake it to check the retained contract.
    render_hook(view, "curve_split_inspection", %{})
    assert_reply(view, %{state: %{generation: proposed}})
    assert proposed not in [generating, revoked]
    render_async(view)
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#curve-split-error")
  end

  test "Show and a setting Generating isn't for leave it running; new marks stop it", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_split")
    render_hook(view, "curve_split_open", %{"object" => "snow"})
    mark(view, [%{"at" => @head}])
    view |> element("#curve-split-continue") |> render_click()
    assert has_element?(view, "#curve-split-busy", "Generating curve")

    # Generating has no Show attached control. Fake the stale click to prove it stays running.
    refute has_element?(view, "#curve-split-show-attached")
    render_hook(view, "curve_split_command", %{"name" => "show_attached"})

    view
    |> element("#curve-split-form")
    |> render_change(%{"_target" => ["snap"], "snap" => "false"})

    assert has_element?(view, "#curve-split-busy", "Generating curve")
    assert %{busy: true} = last_push(view)
    mark(view, [%{"at" => [0, 0, 10]}])
    refute has_element?(view, "#curve-split-busy")
    # The viewer hears it stopped too, or it keeps blocking taps.
    assert %{busy: false} = last_push(view)
  end

  # Open on the snowman, its head marked, Generated: step 2, fresh.
  defp surface(view) do
    render_hook(view, "curve_split_open", %{"object" => "snow"})
    mark(view, [%{"at" => @head}])
    view |> element("#curve-split-continue") |> render_click()
    drain()
    render_async(view, 60_000)
    assert_push_event(view, "viewer:curve_split", %{step: "surface", busy: false, fresh: true})
    refute has_element?(view, "#curve-split-apply[disabled]")
  end

  # The Oban queue, once Generating's or the plugin's job is in.
  # What the server last pushed to the viewer's Curve split mode.
  defp last_push(%{proxy: {ref, _topic, _}} = view, last \\ nil) do
    receive do
      {^ref, {:push_event, "viewer:curve_split", payload}} -> last_push(view, payload)
    after
      0 -> last
    end
  end

  # Generating on the head, then the exact loaded set and acceptance, as the viewer sends
  # them. Returns the registered state and the candidate's descriptor.
  defp accepted!(view) do
    pid = view.pid
    :erlang.trace(pid, true, [:receive])
    render_hook(view, "curve_split_open", %{"object" => "snow"})
    mark(view, [%{"at" => @head}])
    view |> element("#curve-split-continue") |> render_click()
    drain()
    render_async(view, 60_000)

    assert_push_event(view, "viewer:curve_split", %{
      step: "surface",
      preview: %{result: %{"ok" => true, "candidate" => candidate}}
    })

    assert_receive {:trace, ^pid, :receive, {:cut_plan_checked, _, {:ok, registered}}}, 60_000
    assert registered.registered and not registered.loaded

    ack = %{
      "candidate" => registered.binding.candidate,
      "pose" => registered.binding.pose,
      "patch" => registered.binding.patch,
      "generation" => registered.generation,
      "assets" => registered.required_assets
    }

    # No client sends these legacy inspection events. Fake the handshake.
    for {event, step} <- [
          {"curve_split_inspection_loaded", :loaded},
          {"curve_split_inspection_accept", :accepted}
        ] do
      render_hook(view, event, ack)
      assert_reply(view, %{pending: true})

      assert_receive {:trace, ^pid, :receive, {:cut_plan_checked, _, {:ok, %{^step => true}}}},
                     60_000
    end

    :erlang.trace(pid, false, [:receive])
    {registered, Map.take(candidate, ~w(id manifest_sha256))}
  end

  defp apply!(project, scope, descriptor) do
    args = %{"plugin" => "curve_split", "candidate" => descriptor, "actor" => scope}

    with {:ok, plan} <- Clay.Plugins.Run.plan(project, args),
         do: Clay.Plugins.Run.execute(project, plan, source: :user)
  end

  defp drain do
    Oban.Testing.assert_enqueued(
      [repo: Clay.Repo, worker: Clay.Jobs.Worker, queue: :pipeline],
      to_timeout(second: 15)
    )

    Oban.drain_queue(queue: :pipeline)
  end
end
