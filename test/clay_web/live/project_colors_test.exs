defmodule ClayWeb.ProjectColorsTest do
  # The Colors panel (docs/DESIGN.md 7.7): the workspace is app config, so these tests
  # can't run alongside others that swap it.
  # shared: application config plugins_dir, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Projects, Scene}

  @sha String.duplicate("b", 64)
  @beige "#f7e6de"

  setup_all do
    plugins =
      Path.join(
        System.tmp_dir!(),
        "clay_project_colors_plugins_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(plugins)
    fixtures = Application.fetch_env!(:clay, :plugins_dir)

    for dir <- File.ls!(fixtures),
        do: File.ln_s!(Path.join(fixtures, dir), Path.join(plugins, dir))

    File.ln_s!(Path.expand("plugins/print_extras"), Path.join(plugins, "print_extras"))
    Application.put_env(:clay, :plugins_dir, plugins)
    Clay.Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, fixtures)
      Clay.Plugins.reload()
      File.rm_rf!(plugins)
    end)

    :ok
  end

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_project_colors_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    dir = Path.join(tmp, "zt_live")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    File.write!(Path.join(dir, "zt_live.scad"), "cube(10);\n")
    # A manifest, so mounting doesn't start a render.
    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      ~s({"version": 1, "objects": [], "negatives": [], "collisions": []})
    )

    %{project: Projects.get!("zt_live"), dir: dir}
  end

  # A rendered STL of 12 facets for the default part, which Colors needs to open.
  defp rendered(project) do
    stl = Clay.Assembly.stl_path(project, "main")
    File.mkdir_p!(Path.dirname(stl))
    File.write!(stl, [String.duplicate(" ", 80), <<12::little-32>>, String.duplicate(<<0>>, 600)])
  end

  defp rule(face, area),
    do: %{
      "at" => [5.0, 5.0, 10.0],
      "face" => face,
      "area_mm2" => area,
      "part_mm2" => 600.0,
      "stl_sha256" => @sha
    }

  defp stroke(color, face, area \\ 100.0),
    do: %{"color" => color, "material" => "pla", "erase" => false, "part" => rule(face, area)}

  test "opens from the part's menu, follows the viewer's strokes and the picked colour", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live?tab=objects&sel=main")

    view |> element("#object-menu-colors") |> render_click()
    assert has_element?(view, "#colors-panel[data-object=main]")
    assert has_element?(view, "#colors-tip")
    assert has_element?(view, "#colors-apply[disabled]")

    assert_push_event(view, "viewer:color", %{
      on: true,
      object: "main",
      strokes: [],
      locked: [],
      show: true,
      busy: false,
      current: %{"color" => @beige, "material" => "pla", "name" => "PLA Basic Beige"}
    })

    # Strokes the viewer paints come back with a reply it shows.
    render_hook(view, "viewer:color_strokes", %{
      "object" => "main",
      "strokes" => [stroke(@beige, 3), stroke(@beige, 7)],
      "areas" => [%{"color" => @beige, "material" => "pla", "area_mm2" => 132}]
    })

    assert_reply(view, %{ok: true})
    refute has_element?(view, "#colors-tip")
    assert has_element?(view, "#colors-row-pla-f7e6de", "22% · 2 strokes")
    refute has_element?(view, "#colors-apply[disabled]")

    render_hook(view, "viewer:color_strokes", %{
      "object" => "main",
      "strokes" => [%{"color" => "red", "part" => %{}}]
    })

    assert_reply(view, %{error: "Couldn't keep the strokes: " <> _})

    # A chip is the colour to paint with next; the viewer hears of it.
    view |> element("#colors-add") |> render_click()
    assert has_element?(view, "#colors-filament")
    view |> element("#colors-filament-swatch-pla-000000") |> render_click()
    refute has_element?(view, "#colors-filament")
    assert has_element?(view, "#colors-chip-pla-000000[aria-pressed=true]")

    assert_push_event(view, "viewer:color", %{
      current: %{"color" => "#000000", "material" => "pla", "name" => "PLA Basic Black"},
      strokes: nil
    })

    view |> element("#colors-chip-pla-f7e6de") |> render_click()
    assert_push_event(view, "viewer:color", %{current: %{"color" => @beige}})

    # Change on a row: the viewer recolours every stroke of that colour and reports them.
    view |> element("#colors-change-pla-f7e6de") |> render_click()
    view |> element("#colors-filament-swatch-pla-000000") |> render_click()

    assert_push_event(view, "viewer:color", %{
      command: %{
        name: "recolor",
        from: %{"color" => @beige, "material" => "pla"},
        to: %{"color" => "#000000", "erase" => false}
      }
    })

    render_hook(view, "viewer:color_strokes", %{
      "object" => "main",
      "strokes" => [stroke("#000000", 3), stroke("#000000", 7)]
    })

    assert has_element?(view, "#colors-row-pla-000000")

    view |> element("#colors-clear") |> render_click()
    assert_push_event(view, "viewer:color", %{command: %{name: "clear"}})
    refute has_element?(view, "#colors-rows")

    view |> element("#colors-show") |> render_click()
    assert_push_event(view, "viewer:color", %{show: false})

    view |> element("#colors-close") |> render_click()
    refute has_element?(view, "#colors-panel")
    assert_push_event(view, "viewer:color", %{on: false})
  end

  test "a painted part reopens with its strokes; paint from other rules is locked under them", %{
    conn: conn,
    project: project
  } do
    rendered(project)

    paint = [
      %{
        "color" => "#2c3a5a",
        "material" => "pla",
        "region" => %{"include" => [%{"z" => [0, 1]}]}
      },
      %{
        "color" => @beige,
        "material" => "pla",
        "region" => %{"include" => [%{"part" => rule(4, 50.0)}]}
      }
    ]

    scene = Scene.load(project)

    :ok =
      Scene.save(project, %{
        scene
        | objects:
            Enum.map(scene.objects, fn o ->
              %{o | print: %{"extras" => %{"print_extras" => %{"paint" => paint}}}}
            end)
      })

    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    render_hook(view, "color_open", %{"object" => "main"})

    assert_push_event(view, "viewer:color", %{
      object: "main",
      locked: [1],
      strokes: [%{"color" => @beige, "part" => %{"face" => 4}}]
    })

    assert has_element?(view, "#colors-locked")
    assert has_element?(view, "#colors-row-pla-f7e6de")
    assert has_element?(view, "#colors-apply[disabled]")

    # Closed unapplied, the strokes come back with it for the session.
    render_hook(view, "viewer:color_strokes", %{"object" => "main", "strokes" => []})
    view |> element("#colors-close") |> render_click()
    render_hook(view, "color_open", %{"object" => "main"})
    assert_push_event(view, "viewer:color", %{on: true, strokes: []})
    refute has_element?(view, "#colors-apply[disabled]")
  end

  test "the agent's show_user opens Colors with its strokes unapplied, and closes it", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    ref = make_ref()

    proposal = [%{"color" => @beige, "material" => "pla", "part" => %{"at" => [5, 5, 10]}}]

    send(
      view.pid,
      {:show_user, %{"color" => %{"object" => "main", "strokes" => proposal}}, self(), ref}
    )

    assert_receive {:shown, ^ref}
    # The ack comes before the panel opens: a render waits for it.
    render(view)

    assert_push_event(view, "viewer:color", %{
      on: true,
      strokes: [
        %{"color" => @beige, "name" => "PLA Basic Beige", "part" => %{"at" => [5, 5, 10]}}
      ]
    })

    assert has_element?(view, "#colors-panel")
    refute has_element?(view, "#colors-apply[disabled]")

    send(view.pid, {:show_user, %{"color" => false}, self(), ref})
    assert_receive {:shown, ^ref}
    refute has_element?(view, "#colors-panel")
  end

  test "a reconnect gives the viewer's unapplied strokes back, and Colors opens with them", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")

    render_hook(view, "color_open", %{"object" => "main", "strokes" => [stroke(@beige, 3)]})

    assert_push_event(view, "viewer:color", %{
      on: true,
      strokes: [%{"color" => @beige, "part" => %{"face" => 3}}]
    })

    assert has_element?(view, "#colors-row-pla-f7e6de")
    refute has_element?(view, "#colors-apply[disabled]")
  end

  test "the agent paints the open part: the session follows, and keeps the person's strokes", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    render_hook(view, "color_open", %{"object" => "main"})
    assert_push_event(view, "viewer:color", %{on: true, strokes: [], locked: []})

    paint = fn entries ->
      scene = Scene.load(project)
      put = &%{&1 | print: %{"extras" => %{"print_extras" => %{"paint" => entries}}}}
      :ok = Scene.save(project, %{scene | objects: Enum.map(scene.objects, put)})
      send(view.pid, {:viewer, :scene, Clay.Assembly.manifest(project)})
    end

    band = %{
      "color" => "#2c3a5a",
      "material" => "pla",
      "region" => %{"include" => [%{"z" => [0, 1]}]}
    }

    agent = %{
      "color" => @beige,
      "material" => "pla",
      "region" => %{"include" => [%{"part" => rule(4, 50.0)}]}
    }

    # Nothing of the person's yet: the session takes the agent's strokes and its locked paint.
    paint.([band, agent])

    assert_push_event(view, "viewer:color", %{locked: [1], strokes: [%{"part" => %{"face" => 4}}]})

    assert has_element?(view, "#colors-locked")
    assert has_element?(view, "#colors-apply[disabled]")
    refute has_element?(view, "#colors-changed")

    # The person's strokes stay, and the panel says Apply replaces what the agent painted.
    render_hook(view, "viewer:color_strokes", %{
      "object" => "main",
      "strokes" => [stroke(@beige, 3)]
    })

    paint.([band])
    assert_push_event(view, "viewer:color", %{locked: [1], strokes: nil})
    assert has_element?(view, "#colors-changed")
    refute has_element?(view, "#colors-apply[disabled]")

    # The agent's plugin runs keep their banner while the panel is open.
    id = Clay.Jobs.start(project.id, "plugin", fn _ -> {:ok, "painted"} end)
    assert has_element?(view, "#job-#{id}")
  end

  test "show_user checks the agent's strokes before the page sees them", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    call = &Clay.MCP.Tools.call("show_user", %{"color" => &1}, "zt_live")
    text = fn %{content: [%{text: text} | _]} -> text end

    bad = %{"object" => "main", "strokes" => [%{"color" => "beige", "part" => %{"at" => [1, 2]}}]}
    assert %{isError: true} = result = call.(bad)
    assert text.(result) =~ "color.strokes: strokes[0].color must be #rrggbb"
    assert text.(call.(%{"object" => "ghost"})) =~ "color.object must be a part. Parts: main"

    strokes = [
      %{"color" => @beige, "material" => "pla", "part" => %{"at" => [5, 5, 10]}},
      %{"erase" => true, "part" => %{"at" => [5, 5, 0]}}
    ]

    result = call.(%{"object" => "main", "strokes" => strokes})
    assert %{isError: false} = result
    assert text.(result) =~ "Colors open on main with 2 proposed strokes, not applied yet"
    assert_push_event(view, "viewer:color", %{on: true, strokes: [_, %{"erase" => true}]})

    assert text.(call.(false)) =~ "Colors closed"
    assert_push_event(view, "viewer:color", %{on: false})
  end

  test "the Plugins sheet's print extras row opens Colors; Texture and Colors take turns", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live?sheet=plugins")
    render_async(view)

    view |> element("#plugin-print_extras") |> render_click()
    assert has_element?(view, "#colors-panel")

    view |> element("#quick-texture") |> render_click()
    assert has_element?(view, "#texture-panel")
    refute has_element?(view, "#colors-panel")
    assert_push_event(view, "viewer:color", %{on: false})
  end

  test "a part that hasn't rendered can't open Colors", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    render_hook(view, "color_open", %{"object" => "main"})
    refute has_element?(view, "#colors-panel")
    assert render(view) =~ "hasn&#39;t rendered yet"
  end

  @tag :openscad
  @tag spec: "clay.studio_feedback.pending"
  test "Apply runs print_extras: the scene's paint holds part rules, and it reopens with them", %{
    conn: conn,
    dir: dir
  } do
    File.rm!(Path.join(dir, ".clay/out/scene.json"))
    {:ok, view, _html} = live(conn, ~p"/p/zt_live")
    render_async(view, 60_000)

    render_hook(view, "color_open", %{"object" => "main"})
    assert_push_event(view, "viewer:color", %{on: true, strokes: []})

    # The top of the 10 mm cube: the natural part there, as the agent would name it.
    render_hook(view, "viewer:color_strokes", %{
      "object" => "main",
      "strokes" => [%{"color" => @beige, "material" => "pla", "part" => %{"at" => [5, 5, 10]}}]
    })

    view |> element("#colors-apply") |> render_click()
    assert_push_event(view, "viewer:color", %{busy: true})

    Oban.Testing.assert_enqueued(
      [repo: Clay.Repo, worker: Clay.Jobs.Worker, queue: :pipeline],
      to_timeout(second: 15)
    )

    job = Enum.find(Clay.Jobs.list(Projects.get!("zt_live").id), &(&1.kind == "plugin"))
    Clay.Jobs.update(job.id, stage: "Colors: painting", fraction: 0.6)
    assert has_element?(view, "#colors-apply[aria-busy=true][data-job-progress]")
    assert has_element?(view, "#colors-apply-peek[aria-busy=true][data-job-progress]")
    refute has_element?(view, "#job-#{job.id}")
    Oban.drain_queue(queue: :pipeline)
    html = render_async(view, 60_000)
    assert html =~ "Painted Zt live in 1 color"
    refute has_element?(view, "#colors-panel")
    assert_push_event(view, "viewer:color", %{on: false})

    project = Projects.get!("zt_live")
    [run] = Clay.Plugins.runs(project)
    assert %{"plugin" => "print_extras", "status" => "ok", "source" => "user"} = run
    assert run["args"]["params"]["repaint"] == true

    %{print: print} = Scene.get(Scene.load(project), "main")

    assert [%{"color" => @beige, "region" => %{"include" => [%{"part" => part}]}}] =
             get_in(print, ["extras", "print_extras", "paint"])

    assert %{"at" => _, "face" => _, "area_mm2" => _, "stl_sha256" => _} = part

    render_hook(view, "color_open", %{"object" => "main"})

    assert_push_event(view, "viewer:color", %{
      on: true,
      strokes: [%{"color" => @beige, "part" => ^part}]
    })
  end

  test "simplify colors and clean stray specks push replace_strokes for 1-step Cmd-Z undo", %{
    conn: conn,
    project: project
  } do
    rendered(project)
    {:ok, view, _html} = live(conn, ~p"/p/zt_live?tab=objects&sel=main")
    render_hook(view, "color_open", %{"object" => "main"})

    render_hook(view, "viewer:color_strokes", %{
      "object" => "main",
      "strokes" => [
        stroke("#dc2626", 1, 120.0),
        stroke("#2563eb", 2, 110.0),
        stroke("#16a34a", 3, 100.0),
        stroke("#b91c1c", 4, 2.0),
        stroke("#f59e0b", 5, 1.5)
      ]
    })

    assert has_element?(view, "#colors-simplify-group")
    assert has_element?(view, "#colors-clean-specks")
    assert has_element?(view, "#colors-simplify")

    # Adjust speck threshold and clean stray specks (< 5 mm²).
    view
    |> form("#colors-simplify-form", %{"speck_mm2" => "5"})
    |> render_change()

    view |> element("#colors-clean-specks") |> render_click()

    assert_push_event(view, "viewer:color", %{
      min_island_mm2: 5.0,
      command: %{name: "replace_strokes", min_island_mm2: 5.0, strokes: [_, _, _]}
    })

    # Reduce remaining colors down to 2 filaments (base + 1 painted color).
    view
    |> form("#colors-simplify-form", %{"target_filaments" => "2"})
    |> render_change()

    view |> element("#colors-simplify") |> render_click()

    assert_push_event(view, "viewer:color", %{
      command: %{name: "replace_strokes"}
    })
  end
end
