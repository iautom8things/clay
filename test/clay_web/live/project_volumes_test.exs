defmodule ClayWeb.ProjectVolumesTest do
  # A volume (a hole carved into a part, or a block added to it) in the app before the app
  # edits volumes: it lists under its part, its inspector reads only, and nothing offers it
  # as a role, a pin or a thing to tune. The workspace is app config, so these can't run
  # alongside other tests.
  # shared: application config settings_file, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui

  setup :register_and_log_in_local_owner

  import Phoenix.LiveViewTest

  alias Clay.{Projects, Scene, Settings}
  alias Clay.Plugins.Runs
  alias Clay.Scene.Volume

  @moduletag :tmp_dir

  @hole %{"type" => "primitive", "shape" => "cylinder", "d" => 6, "h" => 3.2}
  @slot %{"type" => "primitive", "shape" => "box", "size" => [12, 4, 3]}

  setup_all do
    prev_scad = Application.get_env(:clay, :openscad)

    fake_scad =
      Path.join(System.tmp_dir!(), "clay-vol-fast-openscad-#{System.unique_integer([:positive])}")

    File.write!(fake_scad, "#!/bin/sh\nexit 1\n")
    File.chmod!(fake_scad, 0o755)
    Application.put_env(:clay, :openscad, fake_scad)

    on_exit(fn ->
      if prev_scad,
        do: Application.put_env(:clay, :openscad, prev_scad),
        else: Application.delete_env(:clay, :openscad)

      File.rm(fake_scad)
    end)

    :ok
  end

  setup %{tmp_dir: tmp, scope: scope} do
    previous = Application.fetch_env!(:clay, :workspace)
    settings = Application.get_env(:clay, :settings_file)
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :settings_file, Path.join(tmp, "settings.json"))

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Application.put_env(:clay, :settings_file, settings)
    end)

    dir = Path.join(tmp, "zt_vol")
    File.mkdir_p!(Path.join(dir, ".clay/out"))
    # An empty scene, so the main .scad isn't added as a part of its own.
    File.write!(Path.join(dir, ".clay/scene.json"), ~s({"version": 1, "objects": []}))

    File.write!(
      Path.join(dir, "zt_vol.scad"),
      "// Width\nwidth = 60; // [10:100]\ncube([width, 40, 22]);\n"
    )

    File.write!(
      Path.join(dir, "lamp.scad"),
      "// Shade\nshade = 30; // [10:80]\ncylinder(d = shade, h = 40);\n"
    )

    {:ok, _} =
      Scene.add_objects(Projects.get!("zt_vol"), [
        %{
          "id" => "stand",
          "name" => "Stand",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "zt_vol.scad"}
        },
        %{
          "id" => "stand_hole",
          "name" => "Hole",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "stand",
          "anchor" => "base",
          "source" => @hole,
          "transform" => %{"translate" => [0, 0, -0.2]}
        },
        %{
          "id" => "stand_slot",
          "name" => "Slot",
          "role" => "volume",
          "volume" => %{"kind" => "carve", "fit" => "slip"},
          "parent" => "stand",
          "source" => @slot,
          "transform" => %{"translate" => [10, 0, 5], "rotate" => [0, 90, 0]}
        },
        %{
          "id" => "lamp",
          "name" => "Lamp",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "lamp.scad"}
        },
        %{
          "id" => "tape",
          "name" => "Tape",
          "role" => "fixture",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 40, 20]}
        }
      ])

    rendered(dir, %{})
    {:ok, project} = Projects.get(scope, "zt_vol")
    %{dir: dir, project: project}
  end

  # The last render's manifest, with what it said about each object. Having one means
  # mounting starts no render.
  defp rendered(dir, said) do
    rows =
      for id <- Enum.uniq(~w(stand stand_hole stand_slot lamp tape) ++ Map.keys(said)),
          do: Map.merge(%{"id" => id}, Map.get(said, id, %{}))

    File.write!(
      Path.join(dir, ".clay/out/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => rows, "negatives" => [], "collisions" => []})
    )
  end

  defp texts(view, selector),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(&LazyHTML.text/1)

  test "a volume lists under its part, is excluded from counts/Tune/Pinned-to/Role, and opens a live inspector",
       %{conn: conn, project: project} do
    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "panel",
          "name" => "Panel",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "zt_vol.scad"},
          "laser" => %{"material" => "plywood_3"}
        }
      ])

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    assert has_element?(
             view,
             "#row-stand[style='--depth: 0'] + #row-stand_hole[style='--depth: 1']"
           )

    # The stretched button stays the row's first child, so it takes a real tap.
    assert has_element?(
             view,
             "#row-stand_hole > button.obj-hit:first-child + .k-row-icon[data-tone=neutral]"
           )

    assert texts(view, "#row-stand_hole .k-row-sub") == ["Carves the Stand"]
    assert has_element?(view, "#row-stand_hole button.obj-hit[aria-label='Edit Hole']")
    assert has_element?(view, "#row-stand .obj-eye")
    refute has_element?(view, "#row-stand_hole .obj-eye")
    # Objects count leaves volumes out (stand, lamp, tape, panel = 4).
    assert texts(view, "#tab-objects .k-seg-count") == ["4"]

    # Volume inspector is live-editable, menu holds Duplicate and Delete, Back goes to part.
    view |> element("#row-stand_hole .obj-hit") |> render_click()

    assert has_element?(view, "form#object-form-stand_hole")
    assert has_element?(view, "#volume-effect-stand_hole option[value=carve][selected]")
    assert has_element?(view, "#volume-shape-stand_hole option[value=cylinder][selected]")
    assert has_element?(view, "#dim-d-stand_hole[value='6']")
    assert has_element?(view, "#dim-h-stand_hole[value='3.2']")
    assert has_element?(view, "#volume-fit-stand_hole option[value=''][selected]")
    assert has_element?(view, "#tz-stand_hole[value='-0.2']")
    assert texts(view, "#object-menu [role=menuitem]") == ["Duplicate", "Delete"]
    delete = view |> element("#delete-stand_hole") |> render() |> LazyHTML.from_fragment()
    [click] = delete |> LazyHTML.query("#delete-stand_hole") |> LazyHTML.attribute("phx-click")

    assert [["push", %{"event" => "delete", "loading" => "#object-menu-trigger"}]] =
             Jason.decode!(click)

    view |> element("#inspector-back") |> render_click()
    assert has_element?(view, "#object-form-stand")
    assert has_element?(view, "#volumes-stand")
    assert has_element?(view, "#volume-add-stand-carve")
    assert has_element?(view, "#volume-add-stand-add")

    # A laser part hides the Carve or add volumes group.
    view |> element("#inspector-back") |> render_click()
    view |> element("#row-panel .obj-hit") |> render_click()
    refute has_element?(view, "#volumes-panel")

    # Pinned to and Role in inspector offer no volume.
    view |> element("#inspector-back") |> render_click()
    view |> element("#row-tape .obj-hit") |> render_click()
    assert has_element?(view, "#object-form-tape select[name=parent] option[value=stand]")
    refute has_element?(view, "#object-form-tape select[name=parent] option[value=stand_hole]")
    assert has_element?(view, "#object-form-tape select[name=role] option[value=part]")
    refute has_element?(view, "#object-form-tape select[name=role] option[value=volume]")
    refute has_element?(view, "#object-form-tape select[name=role] option[value=source]")

    # Tune lists no volume, and selecting Hole on Tune shows Stand's parameters.
    view |> element("#tab-tune") |> render_click()
    assert has_element?(view, "#tune-pick-stand")
    assert has_element?(view, "#tune-pick-tape")
    refute has_element?(view, "#tune-pick-stand_hole")
    refute has_element?(view, "#tune-pick-stand_slot")

    view |> element("#tune-pick-lamp") |> render_click()
    assert has_element?(view, "#tune-tab [name=shade]")

    render_hook(view, "viewer:selected", %{"id" => "stand_hole"})
    assert has_element?(view, "#tune-pick-stand[aria-checked=true]")
    assert has_element?(view, "#tune-tab [name=width]")
    refute has_element?(view, "#tune-tab [name=shade]")

    # Pinned to in the Add sheet offers no volume.
    {:ok, add_view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sheet=add")
    add_view |> element("#add-mode-shape") |> render_click()
    assert has_element?(add_view, "#shape-form select[name=parent] option[value=stand]")
    refute has_element?(add_view, "#shape-form select[name=parent] option[value=stand_hole]")
  end

  test "a volume's own issue leads its row and shows in full; one carve of two can't fix its part, so it offers no Delete",
       %{conn: conn, dir: dir} do
    rendered(dir, %{
      "stand" => %{
        "error" => "Clay can't carve the Stand: its surface is inside out.",
        "carve_failed" => true
      },
      "stand_hole" => %{"warnings" => ["Carves nothing: the Stand has no material there."]},
      "stand_slot" => %{"error" => "The Slot didn't render."}
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    assert has_element?(view, "#row-stand_hole .k-row-icon[data-tone=warn]")
    assert texts(view, "#row-stand_hole .k-row-sub") == ["Carves nothing"]
    assert has_element?(view, "#row-stand_slot .k-row-icon[data-tone=fail]")
    assert texts(view, "#row-stand_slot .k-row-sub") == ["The Slot didn't render"]

    view |> element("#row-stand_hole .obj-hit") |> render_click()

    assert has_element?(
             view,
             "#object-form-stand_hole .k-notice[data-tone=warn]",
             "has no material there"
           )

    assert has_element?(view, "#volume-failed-stand_hole", "Clay can't carve the Stand")
    refute has_element?(view, "#volume-failed-stand_hole", "inside out")
    refute has_element?(view, "#volume-failed-stand_hole button")

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")

    assert has_element?(view, "#volume-failed-stand_slot", "The Slot didn't render.")

    assert has_element?(
             view,
             "#volume-failed-stand_slot button[phx-click=delete][phx-value-id=stand_slot]"
           )
  end

  test "of two carves, the one that lost its spot offers Delete, and both rows say the Stand failed",
       %{conn: conn, dir: dir} do
    rendered(dir, %{
      "stand" => %{
        "error" =>
          "Hole lost its spot: the Stand no longer has a Base anchor. Pin it again, or ask in the chat to put the anchor back.",
        "carve_failed" => true
      }
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    for id <- ~w(stand_hole stand_slot) do
      assert has_element?(view, "#row-#{id} .k-row-icon[data-tone=fail]")
      assert texts(view, "#row-#{id} .k-row-sub") == ["Hole lost its spot"]
    end

    view |> element("#row-stand_hole .obj-hit") |> render_click()

    assert has_element?(view, "#volume-failed-stand_hole", "Pin it again")

    assert has_element?(
             view,
             "#volume-failed-stand_hole button[phx-click=delete][phx-value-id=stand_hole]"
           )

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")

    assert has_element?(view, "#volume-failed-stand_slot", "Hole lost its spot")
    refute has_element?(view, "#volume-failed-stand_slot", "Pin it again")
    refute has_element?(view, "#volume-failed-stand_slot button")
  end

  test "a part's only carve offers Delete when carving failed, and not when the part's own code did",
       %{conn: conn, dir: dir, project: project} do
    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "lamp_vent",
          "name" => "Vent",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "lamp",
          "source" => @hole
        }
      ])

    rendered(dir, %{
      "lamp" => %{
        "error" =>
          "Clay can't carve the Lamp: its surface is inside out. Ask in the chat to repair it.",
        "carve_failed" => true
      }
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp_vent")

    assert has_element?(view, "#volume-failed-lamp_vent", "Ask in the chat to repair it")
    assert has_element?(view, "#volume-failed-lamp_vent button[phx-value-id=lamp_vent]")

    rendered(dir, %{
      "lamp" => %{"error" => "ERROR: Parser error in file lamp.scad, line 3: syntax error"}
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp_vent")

    assert has_element?(view, "#volume-failed-lamp_vent", "ERROR")
    refute has_element?(view, "#volume-failed-lamp_vent", "syntax error")
    refute has_element?(view, "#volume-failed-lamp_vent button")
  end

  test "a fit carve says how much it grows and where that fit came from", %{
    conn: conn,
    project: project
  } do
    footer = fn view, id ->
      view |> texts("#object-form-#{id} .k-group-foot") |> hd()
    end

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")

    assert footer.(view, "stand_slot") ==
             "Carved out of the Stand, 0.20 mm bigger each side so it slides in. Clay's default until you measure a fit."

    assert has_element?(view, "#volume-fit-stand_slot option[value=slip][selected]")
    assert has_element?(view, "#tx-stand_slot[value='10']")
    assert has_element?(view, "#rotation-stand_slot", "0° 90° 0°")

    {:ok, _} = Scene.update_object(project, "stand_slot", %{"volume" => %{"fit" => "press"}})
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")

    assert footer.(view, "stand_slot") ==
             "Carved out of the Stand, 0.05 mm bigger each side so it presses in. Clay's default: press fit not measured yet."

    {:ok, _} = Settings.put_fit(project, nil, nil, %{"press" => 0.1, "tried" => ["press"]})
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")

    assert footer.(view, "stand_slot") ==
             "Carved out of the Stand, 0.10 mm bigger each side so it presses in. Measured on your printer."

    # A round carve also grows across by the hole allowance, as catalog holes do.
    {:ok, _} = Scene.update_object(project, "stand_hole", %{"volume" => %{"fit" => "slip"}})

    {:ok, _} =
      Settings.put_fit(project, nil, nil, %{"slip" => 0.15, "hole" => 0.1, "tried" => ["slip"]})

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_hole")

    assert footer.(view, "stand_hole") ==
             "Carved out of the Stand, 0.15 mm bigger each side and 0.10 mm wider across so it slides in. Measured on your printer."

    {:ok, _} = Settings.put_fit(project, nil, nil, %{"hole" => -0.05})
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_hole")
    assert footer.(view, "stand_hole") =~ "0.15 mm bigger each side and 0.05 mm narrower across"

    # A fit measured at 0 cuts it exactly, allowance and all.
    {:ok, _} = Settings.put_fit(project, nil, nil, %{"slip" => 0, "tried" => ["slip"]})
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_hole")

    assert footer.(view, "stand_hole") == "Carved out of the Stand, exactly this size."
  end

  # A block added to `parent`.
  defp block(id, parent),
    do: %{
      "id" => id,
      "name" => "Block",
      "role" => "volume",
      "volume" => %{"kind" => "add"},
      "parent" => parent,
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [12, 12, 12]},
      "transform" => %{"translate" => [0, 0, 21.8]}
    }

  test "an add lists as what it does, and its inspector says only what its part keeps open", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    {:ok, _} = Scene.add_objects(project, [block("stand_block", "stand")])

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")
    assert texts(view, "#row-stand_block .k-row-sub") == ["Adds to the Stand"]

    view |> element("#row-stand_block .obj-hit") |> render_click()

    assert has_element?(
             view,
             "#volume-effect-stand_block option[value=add][selected]"
           )

    assert view |> texts("#object-form-stand_block .k-group-foot") |> hd() ==
             "Joins the Stand. The pockets Clay cuts for what the Stand holds and its hardware holes stay open. A hole cut by hand in its code gets filled."

    # After Texture the lamp is a mesh with no code, so an add made then keeps nothing open,
    # while one its source carries keeps what the source's code cuts.
    textured(project, dir)

    {:ok, _} =
      Scene.add_objects(project, [block("lamp_lug", "lamp"), block("lamp_block", "lamp_src")])

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp_lug")

    assert view |> texts("#object-form-lamp_lug .k-group-foot") |> hd() ==
             "Joins the Lamp. It fills any hole it covers, since Clay can't keep the Lamp's holes open."

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp_block")

    assert view |> texts("#object-form-lamp_block .k-group-foot") |> hd() =~
             "Joins the Lamp. The pockets Clay cuts for what the Lamp holds"
  end

  # Each kind's row and inspector are their own clauses, so a kind this build can apply
  # with no words of its own would crash the project page.
  test "every volume kind lists under its part and opens its inspector", %{
    conn: conn,
    project: project
  } do
    objects =
      for kind <- Volume.kinds() do
        volume =
          if kind == "settings",
            do: %{"kind" => "settings", "settings" => Volume.presets()["stronger"]},
            else: %{"kind" => kind}

        %{
          "id" => "stand_#{kind}",
          "role" => "volume",
          "volume" => volume,
          "parent" => "stand",
          "source" => @hole
        }
      end

    {:ok, _} = Scene.add_objects(project, objects)
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    for kind <- Volume.kinds() do
      id = "stand_#{kind}"
      assert has_element?(view, "#row-#{id}[style='--depth: 1']")
      view |> element("#row-#{id} .obj-hit") |> render_click()
      assert has_element?(view, "#object-form-#{id} .k-group-foot")
      view |> element("#inspector-back") |> render_click()
      view |> element("#inspector-back") |> render_click()
    end
  end

  # The lamp after the Texture fixture ran on it with a hole already carved: the hole
  # moved to the lamp's source, which carves it before the plugin sees the lamp. The
  # source has changed since, so the lamp is out of date.
  defp textured(project, dir) do
    run = "20261021-120000-texture-ab12"

    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "lamp_src",
          "name" => "Lamp (before Surface texture)",
          "role" => "source",
          "source" => %{"type" => "scad", "file" => "lamp.scad"},
          "parent" => "lamp",
          "visible" => false
        }
      ])

    {:ok, _} =
      Scene.update_object(project, "lamp", %{
        "source" => %{"type" => "mesh", "file" => "#{Runs.rel(run)}/out/lamp.stl"},
        "derived" => %{
          "from" => "lamp_src",
          "plugin" => "texture",
          "run" => run,
          "output" => "mesh"
        }
      })

    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "lamp_hole",
          "name" => "Hole",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "lamp_src",
          "source" => @hole,
          "transform" => %{"translate" => [0, 0, 37]}
        }
      ])

    File.mkdir_p!(Runs.dir(project, run))
    Runs.write(project, %{"id" => run, "baseline" => %{"lamp_src" => "before the hole moved"}})
    File.mkdir_p!(Path.join(dir, ".clay/out/objects"))
    File.write!(Path.join(dir, ".clay/out/objects/lamp_src.stl"), "the carved lamp")
  end

  test "a hole the lamp's source carves lists under the lamp, and the lamp's notice says a re-run carves it, or adds what the source adds",
       %{conn: conn, project: project, dir: dir} do
    textured(project, dir)
    rendered(dir, %{})
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    assert has_element?(
             view,
             "#row-lamp[style='--depth: 0'] + #row-lamp_hole[style='--depth: 1']"
           )

    assert texts(view, "#row-lamp_hole .k-row-sub") == ["Carves the Lamp · under Surface texture"]

    # A plugin that has since been uninstalled goes by its id.
    lamp = Scene.get(Scene.load(project), "lamp")

    {:ok, _} =
      Scene.update_object(project, "lamp", %{"derived" => %{lamp.derived | "plugin" => "gone"}})

    {:ok, gone, _html} = live(conn, ~p"/p/zt_vol?tab=objects")
    assert texts(gone, "#row-lamp_hole .k-row-sub") == ["Carves the Lamp · under gone"]
    {:ok, _} = Scene.update_object(project, "lamp", %{"derived" => lamp.derived})

    view |> element("#row-lamp .obj-hit") |> render_click()

    assert has_element?(
             view,
             "#stale-lamp",
             "What it was made from changed. Re-run Surface texture to carve Hole."
           )

    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "lamp_slot",
          "name" => "Slot",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "lamp_src",
          "source" => @slot
        }
      ])

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp")
    assert has_element?(view, "#stale-lamp", "Re-run Surface texture to carve Hole and Slot.")

    # An add the source carries lists and reads the same way, by what it does.
    {:ok, _} =
      Scene.add_objects(project, [
        %{
          "id" => "lamp_block",
          "name" => "Block",
          "role" => "volume",
          "volume" => %{"kind" => "add"},
          "parent" => "lamp_src",
          "source" => @slot
        }
      ])

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    assert texts(view, "#row-lamp_block .k-row-sub") == [
             "Adds to the Lamp · under Surface texture"
           ]

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp")

    assert has_element?(
             view,
             "#stale-lamp",
             "Re-run Surface texture to carve Hole and Slot and add Block."
           )

    {:ok, _} = Scene.remove_object(project, "lamp_hole")
    {:ok, _} = Scene.remove_object(project, "lamp_slot")
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp")
    assert has_element?(view, "#stale-lamp", "Re-run Surface texture to add Block.")

    {:ok, _} = Scene.remove_object(project, "lamp_block")
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=lamp")

    assert has_element?(
             view,
             "#stale-lamp",
             "What it was made from changed. Run Surface texture again to catch up."
           )
  end

  test "a hole the lamp's source carves shows the source's failure in its row and its inspector, offers Delete, and Back goes to the lamp",
       %{conn: conn, project: project, dir: dir} do
    textured(project, dir)

    rendered(dir, %{
      "lamp_src" => %{"error" => "Hole lost its spot: the Lamp no longer has a Top anchor."}
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    # The row lists under the lamp but reads the source that carves it.
    assert has_element?(view, "#row-lamp_hole .k-row-icon[data-tone=fail]")
    assert texts(view, "#row-lamp_hole .k-row-sub") == ["Hole lost its spot"]

    view |> element("#row-lamp_hole .obj-hit") |> render_click()

    assert has_element?(view, "#volume-failed-lamp_hole", "the Lamp no longer has a Top anchor")

    assert has_element?(
             view,
             "#volume-failed-lamp_hole button[phx-click=delete][phx-value-id=lamp_hole]"
           )

    view |> element("#inspector-back") |> render_click()
    assert has_element?(view, "#object-form-lamp")
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "volume_add seats a volume onto a raycast face, selects it, and Undo removes it", %{
    conn: conn,
    project: project,
    dir: dir
  } do
    rendered(dir, %{
      "stand" => %{
        "bbox" => %{"min" => [-30, -20, 0], "max" => [30, 20, 22], "size" => [60, 40, 22]}
      }
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand")

    render_hook(view, "volume_add", %{
      "parent" => "stand",
      "kind" => "carve",
      "hit" => %{"p" => [30.0, 0.0, 11.0], "n" => [1.0, 0.0, 0.0], "wall" => 12.0}
    })

    scene = Scene.load(project)
    added = Enum.find(scene.objects, &(&1.id == "stand_hole_2"))
    assert added.role == "volume"
    assert added.volume == %{"kind" => "carve"}
    assert added.source["shape"] == "cylinder"
    # Seated on the +X face (normal [1, 0, 0]): volume's local +Z aligns with +X
    m = Clay.Scene.Math.from_transform(added.transform)
    origin = Clay.Scene.Math.transform_point(m, [0, 0, 0])
    tip = Clay.Scene.Math.transform_point(m, [0, 0, 1])
    z_axis = Enum.zip_with(tip, origin, fn b, a -> Float.round(b - a, 3) end)
    assert z_axis == [1.0, 0.0, 0.0]
    assert Enum.at(added.transform["translate"], 0) < 30.0
    assert has_element?(view, "#object-form-stand_hole_2")
    assert has_element?(view, "#toast-undo")
    assert has_element?(view, "#undo-button:not([disabled])")

    # Deleting a volume selects its parent part instead of clearing selection.
    view |> element("#delete-stand_hole_2") |> render_click()
    assert has_element?(view, "#object-form-stand")
    assert Scene.get(Scene.load(project), "stand_hole_2") == nil
  end

  test "editable volume inspector updates effect, fit, and shape (keeping sphere place)", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")

    # Switch carve -> add drops fit
    render_hook(view, "object_change", %{
      "object_id" => "stand_slot",
      "_target" => ["volume", "effect"],
      "volume" => %{"effect" => "add"}
    })

    v = Scene.get(Scene.load(project), "stand_slot")
    assert v.volume == %{"kind" => "add"}

    # Switch back to carve and set press fit
    render_hook(view, "object_change", %{
      "object_id" => "stand_slot",
      "_target" => ["volume", "effect"],
      "volume" => %{"effect" => "carve"}
    })

    render_hook(view, "object_change", %{
      "object_id" => "stand_slot",
      "_target" => ["volume", "fit"],
      "volume" => %{"fit" => "press"}
    })

    v = Scene.get(Scene.load(project), "stand_slot")
    assert v.volume == %{"kind" => "carve", "fit" => "press"}

    # Convert box [12, 4, 3] rotated [0, 90, 0] -> sphere shifts translate along its local +Z (+X in parent) by h/2 = 1.5 mm
    render_hook(view, "object_change", %{
      "object_id" => "stand_slot",
      "_target" => ["src", "shape"],
      "src" => %{"shape" => "sphere"}
    })

    v = Scene.get(Scene.load(project), "stand_slot")
    assert v.source["shape"] == "sphere"
    assert v.transform["translate"] == [11.5, 0, 5]
  end

  test "duplicating a side-face volume shifts along its local face axis", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand_slot")
    # stand_slot has rotate [0, 90, 0], so its local X axis points along -Z in parent frame.
    view |> element("#duplicate-stand_slot") |> render_click()

    copy = Enum.find(Scene.load(project).objects, &(&1.name == "Slot copy"))
    assert copy != nil
    # X stays at 10 (same side face), Z shifts by -(12 + 4) = -16 -> 5 - 16 = -11
    assert copy.transform["translate"] == [10, 0, -11]
    assert copy.transform["rotate"] == [0, 90, 0]
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "quick_add, viewer:resized, and per-gesture Undo/Redo stack work cleanly", %{
    conn: conn,
    project: project
  } do
    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects")

    # Initially Undo/Redo buttons are disabled
    assert has_element?(view, "#undo-button[disabled]")
    assert has_element?(view, "#redo-button[disabled]")

    # Gesture 1: one-click Add Box
    render_hook(view, "quick_add", %{"shape" => "box"})
    render_async(view, 5_000)
    box = Enum.find(Scene.load(project).objects, &(&1.id == "box"))
    assert box.role == "part"
    assert box.source == %{"type" => "primitive", "shape" => "box", "size" => [40, 40, 40]}
    assert has_element?(view, "#undo-button:not([disabled])")

    # Gesture 2: morph / scale resize via viewer:resized
    render_hook(view, "viewer:resized", %{
      "id" => "box",
      "size" => [65.0, 40.0, 25.0],
      "scale" => [1.625, 1.0, 0.625]
    })

    render_async(view, 5_000)
    box = Scene.get(Scene.load(project), "box")
    assert box.source["size"] == [65, 40, 25]

    # Gesture 3: move via viewer:moved
    matrix = [1, 0, 0, 100, 0, 1, 0, 15, 0, 0, 1, 0, 0, 0, 0, 1]
    render_hook(view, "viewer:moved", %{"id" => "box", "matrix" => matrix})
    render_async(view, 5_000)
    box = Scene.get(Scene.load(project), "box")
    assert box.transform["translate"] == [100, 15, 0]

    # Per-gesture Undo #1 (via bare "undo" like Cmd-Z / header Undo button) reverts ONLY the move!
    render_hook(view, "undo", %{})
    render_async(view, 5_000)
    box = Scene.get(Scene.load(project), "box")
    assert box.source["size"] == [65, 40, 25]
    refute box.transform["translate"] == [100, 15, 0]
    assert has_element?(view, "#redo-button:not([disabled])")

    # Per-gesture Undo #2 reverts ONLY the resize (box back to 40x40x40)!
    render_hook(view, "undo", %{})
    render_async(view, 5_000)
    box = Scene.get(Scene.load(project), "box")
    assert box.source["size"] == [40, 40, 40]

    # Redo (Shift-Cmd-Z / header Redo button) brings back the 65x40x25 resize!
    render_hook(view, "redo", %{})
    render_async(view, 5_000)
    box = Scene.get(Scene.load(project), "box")
    assert box.source["size"] == [65, 40, 25]
  end

  test "unnamed volume gets a friendly default name instead of raw id", %{project: project} do
    {:ok, [vol]} =
      Scene.add_objects(project, [
        %{
          "id" => "stand_unnamed_cut",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "stand",
          "source" => @hole
        }
      ])

    assert vol.name == "Hole"
  end

  test "Clay.Agent.Seen reports newly added boxes, volumes, and resizes to the agent", %{
    project: project
  } do
    Clay.Agent.Seen.commit(project, Clay.Agent.Seen.note(project))

    {:ok, _} =
      Scene.put_object(
        project,
        ClayWeb.SceneActions.quick_primitive_attrs(Scene.load(project).objects, %{}, "box")
      )

    {:ok, _} =
      Scene.update_object(project, "box", %{"source" => %{"size" => [55, 40, 40]}})

    note = Clay.Agent.Seen.note(project)
    assert is_binary(note.text)
    assert note.text =~ "box"
  end

  @tag spec: "clay.studio_shell.direct_cad"
  test "Quick Add, Part inspector, and Volume inspector support Print stronger, Supports here, and No supports here",
       %{conn: conn, project: project, dir: dir} do
    rendered(dir, %{
      "stand" => %{
        "bbox" => %{"min" => [-30, -20, 0], "max" => [30, 20, 22], "size" => [60, 40, 22]}
      }
    })

    {:ok, view, _html} = live(conn, ~p"/p/zt_vol?tab=objects&sel=stand")

    # Quick Add menu and Part inspector both expose Print stronger, Supports here, No supports here
    assert has_element?(view, "#header-volume-settings")
    assert has_element?(view, "#header-volume-supports")
    assert has_element?(view, "#header-volume-no-supports")
    assert has_element?(view, "#volume-add-stand-settings")
    assert has_element?(view, "#volume-add-stand-supports")
    assert has_element?(view, "#volume-add-stand-no_supports")

    # Add a Print stronger modifier zone
    render_hook(view, "volume_add", %{
      "parent" => "stand",
      "kind" => "settings",
      "hit" => %{"p" => [0.0, 0.0, 22.0], "n" => [0.0, 0.0, 1.0], "wall" => 22.0}
    })

    zone = Scene.get(Scene.load(project), "stand_stronger")
    assert zone.role == "volume"
    assert zone.name == "Stronger here"
    assert zone.volume == %{"kind" => "settings", "settings" => Volume.presets()["stronger"]}
    assert has_element?(view, "#volume-effect-stand_stronger option[value=stronger][selected]")
    assert has_element?(view, "#setting-wall_loops-stand_stronger[value='6']")
    assert has_element?(view, "#setting-sparse_infill_density-stand_stronger[value='30']")

    # Switch preset to Solid 100%: drops earlier stronger keys
    render_hook(view, "object_change", %{
      "object_id" => "stand_stronger",
      "_target" => ["volume", "effect"],
      "volume" => %{"effect" => "solid"}
    })

    zone = Scene.get(Scene.load(project), "stand_stronger")
    assert zone.volume == %{"kind" => "settings", "settings" => %{"sparse_infill_density" => 100}}
    assert has_element?(view, "#volume-effect-stand_stronger option[value=solid][selected]")

    # Edit walls to 4 and infill to 40 -> becomes Custom ("Prints differently")
    render_hook(view, "object_change", %{
      "object_id" => "stand_stronger",
      "_target" => ["volume", "settings", "wall_loops"],
      "volume" => %{"settings" => %{"wall_loops" => "4"}}
    })

    render_hook(view, "object_change", %{
      "object_id" => "stand_stronger",
      "_target" => ["volume", "settings", "sparse_infill_density"],
      "volume" => %{"settings" => %{"sparse_infill_density" => "40"}}
    })

    zone = Scene.get(Scene.load(project), "stand_stronger")

    assert zone.volume == %{
             "kind" => "settings",
             "settings" => %{"wall_loops" => 4, "sparse_infill_density" => 40}
           }

    assert has_element?(view, "#volume-effect-stand_stronger option[value=custom][selected]")

    # Switch to Supports here (enforcer), then No supports here (blocker)
    render_hook(view, "object_change", %{
      "object_id" => "stand_stronger",
      "_target" => ["volume", "effect"],
      "volume" => %{"effect" => "supports"}
    })

    assert Scene.get(Scene.load(project), "stand_stronger").volume == %{"kind" => "supports"}
    assert has_element?(view, "#volume-effect-stand_stronger option[value=supports][selected]")

    render_hook(view, "object_change", %{
      "object_id" => "stand_stronger",
      "_target" => ["volume", "effect"],
      "volume" => %{"effect" => "no_supports"}
    })

    assert Scene.get(Scene.load(project), "stand_stronger").volume == %{"kind" => "no_supports"}
    assert has_element?(view, "#volume-effect-stand_stronger option[value=no_supports][selected]")

    # Adding supports and no_supports directly via volume_add
    render_hook(view, "volume_add", %{"parent" => "stand", "kind" => "supports"})
    assert Scene.get(Scene.load(project), "stand_supports").volume == %{"kind" => "supports"}

    render_hook(view, "volume_add", %{"parent" => "stand", "kind" => "no_supports"})

    assert Scene.get(Scene.load(project), "stand_no_supports").volume == %{
             "kind" => "no_supports"
           }
  end
end
