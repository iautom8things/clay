defmodule Clay.Plugins.RunTest do
  # Real runs on a real project: OpenSCAD renders, the fixture plugins in
  # test/support/plugins run as subprocesses, the gate measures with clay-py.
  # shared: application config plugins_dir is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry
  import Clay.PluginFixtures, only: [run_plugin: 2]

  alias Clay.{Assembly, Chat, CutConnections, History, Plugins, Project, Scene}
  alias Clay.Scene.Volume

  @moduletag :openscad
  @moduletag timeout: to_timeout(minute: 5)

  @knob """
  include <.clay/clay.scad>
  h = 10; // [5:40]
  clay_anchor("top", [10, 10, h]);
  difference() {
    cube([20, 20, h]);
    clay_holes();
  }
  """

  setup_all do
    original = Application.fetch_env!(:clay, :plugins_dir)
    openscadpath = System.get_env("OPENSCADPATH")
    dir = Path.join(System.tmp_dir!(), "clay-cut-registry-#{System.unique_integer([:positive])}")
    File.cp_r!(original, dir)

    for id <- ~w(curve_split split),
        do: File.cp_r!(Path.expand("plugins/#{id}"), Path.join(dir, id))

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, original)
      Clay.Plugins.Registry.reload()

      if openscadpath,
        do: System.put_env("OPENSCADPATH", openscadpath),
        else: System.delete_env("OPENSCADPATH")

      File.rm_rf!(dir)
    end)

    Application.put_env(:clay, :plugins_dir, dir)
    Clay.Plugins.Registry.reload()

    template =
      Path.join(System.tmp_dir!(), "clay-plugins-template-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(template, ".clay"))
    File.write!(Path.join(template, "knob.scad"), @knob)
    File.write!(Path.join(template, "base.scad"), "cube([40, 40, 4]);\n")

    scene = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "base",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "base.scad"}
        },
        %{
          "id" => "knob",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "knob.scad", "defines" => %{}},
          "parent" => "base",
          "transform" => %{"translate" => [10, 10, 4]},
          "print" => %{"material" => "petg"}
        },
        %{
          "id" => "screw",
          "role" => "hardware",
          "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12},
          "parent" => "knob",
          "anchor" => "top",
          "holes" => %{"knob" => "clearance"}
        }
      ],
      "joints" => [
        %{
          "id" => "knob_fix",
          "type" => "glue",
          "a" => "knob",
          "b" => "base",
          "purpose" => "The knob is glued to the base."
        }
      ]
    }

    File.write!(Path.join(template, ".clay/scene.json"), Jason.encode!(scene))

    template_project = %Project{
      slug: "zt_plugins_template",
      dir: template,
      title: "Knob",
      main: "knob.scad"
    }

    assert {:ok, _} = Assembly.render(template_project, views: false, broadcast: false)
    on_exit(fn -> File.rm_rf!(template) end)
    %{rendered_template: template}
  end

  setup %{rendered_template: template} do
    unique = "#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-plugins-test-#{unique}")
    File.cp_r!(template, dir)
    project = %Project{slug: "zt_plugins_#{unique}", dir: dir, title: "Knob", main: "knob.scad"}
    Chat.subscribe(Clay.Project.key(project))

    on_exit(fn ->
      History.settle()
      File.rm_rf(dir)
    end)

    %{project: project, dir: dir}
  end

  test "derive keeps ids, joints and holes; restore undoes; a stale source reruns; revert takes it out",
       %{project: p, dir: dir} do
    fuzzy = %{"settings" => %{"fuzzy_skin" => "external"}}

    assert {:ok, _} =
             Scene.update_object(p, "knob", %{
               "print" => %{"material" => "petg", "extras" => %{"print_extras" => fuzzy}}
             })

    assert {:ok, run} =
             run_plugin(p, %{
               "plugin" => "grow",
               "inputs" => %{"object" => "knob"},
               "params" => %{"factor" => "1.1", "paint" => "#ffffff"}
             })

    assert run["status"] == "ok"
    assert run["params"]["factor"] == 1.1
    assert run["placed"]["object"] == "knob"
    assert run["placed"]["source"] == "knob_src"
    assert_received {:rendering, :started}
    assert File.regular?(run["preview_path"])
    assert is_integer(run["before"]) and run["revision"] == run["before"] + 1

    scene = Scene.load(p)
    knob = Scene.get(scene, "knob")
    src = Scene.get(scene, "knob_src")

    assert knob.source == %{
             "type" => "mesh",
             "file" => ".clay/plugins/runs/#{run["id"]}/out/knob.stl"
           }

    assert knob.derived == %{
             "from" => "knob_src",
             "plugin" => "grow",
             "run" => run["id"],
             "output" => "mesh"
           }

    extras = get_in(knob.print, ["extras", "print_extras"])
    assert knob.print == %{"material" => "petg", "extras" => %{"print_extras" => extras}}

    assert %{
             "settings" => %{"fuzzy_skin" => "external", "wall_loops" => "5"},
             "paint" => [%{"color" => "#ffffff", "volume" => "paint.stl"}],
             "filaments" => [%{"color" => "#ffffff"}]
           } = extras

    assert %{role: "source", visible: false, parent: "knob"} = src
    assert src.source["file"] == "knob.scad"
    assert Scene.get(scene, "screw").holes == %{"knob" => "clearance", "knob_src" => "clearance"}
    assert [%{"a" => "knob", "b" => "base"}] = scene.joints

    # The mesh publishes its source's anchors, so the screw stays pinned on top.
    assert %{"top" => _} = Scene.cached_anchors(p)["knob"]

    # The source carved the screw's hole before the plugin saw it.
    assert run["inputs"]["object"]["sha256"] ==
             Clay.Plugins.Runs.sha256(
               Path.join(Clay.Plugins.Runs.dir(p, run["id"]), "in/knob.stl")
             )

    assert_receive {:chat,
                    %{
                      "kind" => "plugin",
                      "run" => run_id,
                      "status" => "ok",
                      "params" => [["Factor", "1.1%"], ["Paint", "#ffffff"]]
                    }}

    assert run_id == run["id"]

    assert Plugins.stale(p, scene) == %{}

    assert Plugins.scene_lines(p, scene) == [
             "knob: made by grow 1.0.0 from knob_src (run #{run["id"]})"
           ]

    # Editing the source makes the knob stale.
    File.write!(Path.join(dir, "knob.scad"), String.replace(@knob, "h = 10;", "h = 14;"))
    {:ok, _} = Assembly.render(p, views: false)
    assert %{"knob" => "knob_src changed since grow ran"} = Plugins.stale(p, Scene.load(p))

    assert {:ok, rerun} = run_plugin(p, %{"rerun" => "knob", "params" => %{"paint" => "#000000"}})

    assert %{"paint" => [%{"color" => "#000000"}], "filaments" => [_]} =
             get_in(Scene.get(Scene.load(p), "knob").print, ["extras", "print_extras"])

    assert rerun["rerun_of"] == run["id"]
    assert rerun["params"]["factor"] == 1.1
    assert_in_delta Enum.at(hd(rerun["outputs"])["bbox"]["size"], 2), 14 * 1.1, 0.01
    scene = Scene.load(p)
    assert Scene.get(scene, "knob").derived["run"] == rerun["id"]
    assert Scene.get(scene, "knob").derived["from"] == "knob_src"
    refute Scene.get(scene, "knob_src2")
    assert Plugins.stale(p, scene) == %{}

    # Undo of the first run: its "before" revision has no plugin in it.
    assert {:ok, _} = History.restore(p, run["before"])
    restored = Scene.load(p)
    assert Scene.get(restored, "knob").source["type"] == "scad"
    refute Scene.get(restored, "knob_src")

    # Back to the rerun's revision, then revert.
    assert {:ok, _} = History.restore(p, rerun["revision"])

    assert {:ok, %{"reverted" => "knob", "source" => "knob_src"}} =
             run_plugin(p, %{"revert" => "knob"})

    scene = Scene.load(p)

    assert Scene.get(scene, "knob").source == %{
             "type" => "scad",
             "file" => "knob.scad",
             "defines" => %{}
           }

    assert get_in(Scene.get(scene, "knob").print, ["extras", "print_extras"]) == fuzzy
    assert Scene.get(scene, "knob").derived == nil
    refute Scene.get(scene, "knob_src")
    assert Scene.get(scene, "screw").holes == %{"knob" => "clearance"}
    assert [%{"a" => "knob"}] = scene.joints
  end

  test "a chain reruns from the bottom up, each run on the object that holds its result",
       %{project: p, dir: dir} do
    {:ok, first} =
      run_plugin(p, %{
        "plugin" => "grow",
        "inputs" => %{"object" => "knob"},
        "params" => %{"factor" => 1.1}
      })

    {:ok, _second} =
      run_plugin(p, %{
        "plugin" => "grow",
        "inputs" => %{"object" => "knob"},
        "params" => %{"factor" => 1.2}
      })

    # The first run's result now lives in knob_src2, made from knob_src.
    assert %{derived: %{"run" => run_id, "from" => "knob_src"}} =
             Scene.get(Scene.load(p), "knob_src2")

    assert run_id == first["id"]

    File.write!(Path.join(dir, "knob.scad"), String.replace(@knob, "h = 10;", "h = 14;"))
    {:ok, _} = Assembly.render(p, views: false)

    assert %{
             "knob" => "knob_src2 is stale itself",
             "knob_src2" => "knob_src changed since grow ran"
           } =
             Plugins.stale(p, Scene.load(p))

    assert {:ok, rerun} = run_plugin(p, %{"rerun" => "knob"})
    assert_in_delta Enum.at(hd(rerun["outputs"])["bbox"]["size"], 2), 14 * 1.1 * 1.2, 0.01

    scene = Scene.load(p)
    assert Plugins.stale(p, scene) == %{}
    assert Scene.get(scene, "knob_src2").derived["from"] == "knob_src"
    assert Scene.get(scene, "knob").derived["from"] == "knob_src2"
  end

  test "a split adds its pieces, a dowel and a joint, repoints joints, and revert takes them out",
       %{project: p} do
    assert {:ok, run} = run_plugin(p, %{"plugin" => "split2", "inputs" => %{"object" => "knob"}})

    scene = Scene.load(p)
    assert run["placed"]["added"] == ["knob_2"]
    assert run["placed"]["hardware"] == ["knob_dowel"]
    assert run["placed"]["joints"] == ["knob_cut"]

    assert %{
             role: "part",
             parent: "knob",
             print: %{"rotate" => [180, 0, 0], "material" => "petg"}
           } = Scene.get(scene, "knob_2")

    assert Scene.get(scene, "knob_2").derived["from"] == "knob_src"
    assert Scene.get(scene, "knob_dowel").holes == %{"knob" => "press", "knob_2" => "press"}

    assert %{"a" => "knob_2", "b" => "knob", "hardware" => ["knob_dowel"]} =
             Enum.find(scene.joints, &(&1["id"] == "knob_cut"))

    assert Clay.Plugins.Text.run(run) =~ "cut knob into 2 pieces"
    assert Clay.Plugins.Text.run(run) =~ "check_assembly next"

    # Removing a piece leaves the source the other piece still uses.
    assert {:ok, _} = Scene.remove_object(p, "knob_2")
    assert Scene.get(Scene.load(p), "knob_src")

    assert {:ok, _} = run_plugin(p, %{"revert" => "knob"})
    scene = Scene.load(p)
    assert Enum.map(scene.objects, & &1.id) |> Enum.sort() == ~w(base knob screw)
    assert Enum.map(scene.joints, & &1["id"]) == ["knob_fix"]
  end

  test "a split of a carved knob leaves the carve on the source its pieces share, listed under piece 1",
       %{project: p} do
    carve(p, "knob_hole", "knob", [5, 5, 7.2])
    carved = mm3(p, "knob")

    assert {:ok, _} = run_plugin(p, %{"plugin" => "split2", "inputs" => %{"object" => "knob"}})

    scene = Scene.load(p)
    hole = Scene.get(scene, "knob_hole")
    assert hole.parent == "knob_src"
    # Both pieces are made from knob_src; the first in scene order stands for it.
    assert Volume.of(scene, hole) == "knob"
    assert_in_delta mm3(p, "knob_src"), carved, 0.5
    # The fixture cuts the knob's 20 x 20 x 10 box in half, and nothing cuts a piece again.
    assert_in_delta mm3(p, "knob"), 2000, 1
    assert_in_delta mm3(p, "knob_2"), 2000, 1

    assert {:ok, run} = run_plugin(p, %{"plugin" => "grow", "inputs" => %{"object" => "knob_2"}})

    assert request_volumes(p, run) == [
             %{"id" => "knob_hole", "name" => "Hole", "kind" => "carve"}
           ]
  end

  # A carve on the knob's top: the knob is 20 x 20 x 10 mm with a screw hole down its middle.
  defp carve(p, id, parent, at) do
    {:ok, _} =
      Scene.add_objects(p, [
        %{
          "id" => id,
          "name" => "Hole",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 4, "h" => 3},
          "parent" => parent,
          "transform" => %{"translate" => at}
        }
      ])

    {:ok, _} = Assembly.render(p, views: false)
  end

  test "texture gets the parts around it through a real request, and drops their copies after",
       %{project: p} do
    assert {:ok, run} = run_plugin(p, %{"plugin" => "texture", "inputs" => %{"object" => "knob"}})

    dir = Clay.Plugins.Runs.dir(p, run["id"])
    object = Jason.decode!(File.read!(Path.join(dir, "request.json")))["inputs"]["object"]

    assert %{"base" => [base], "screw" => [screw]} =
             Map.new(object["neighbours"], &{&1["id"], &1["poses"]})

    # The knob sits at [10, 10, 4] on the base; the screw is pinned to its top anchor.
    assert [Enum.at(base, 3), Enum.at(base, 7), Enum.at(base, 11)] == [-10.0, -10.0, -4.0]
    assert [Enum.at(screw, 3), Enum.at(screw, 7), Enum.at(screw, 11)] == [10.0, 10.0, 10.0]
    assert object["neighbours_left_out"] == []

    assert File.regular?(Path.join([dir, "in", "knob.stl"]))
    assert Path.wildcard(Path.join([dir, "in", "neighbour-*"])) == []
  end

  defp mm3(p, id), do: Assembly.Stl.stats(Assembly.stl_path(p, id)).volume_mm3

  defp request_volumes(p, run),
    do:
      Path.join(Clay.Plugins.Runs.dir(p, run["id"]), "request.json")
      |> File.read!()
      |> Jason.decode!()
      |> get_in(["inputs", "object", "volumes"])

  test "texture over a carve keeps the hole: its source carves it, a move stales the knob, a rerun catches up and revert brings it back",
       %{project: p} do
    {:ok, _} = Assembly.render(p, views: false)
    plain = mm3(p, "knob")
    carve(p, "knob_hole", "knob", [5, 5, 7.2])
    carved = mm3(p, "knob")
    # A d 4 hole 2.8 mm into the top.
    assert_in_delta plain - carved, 34.8, 1

    assert {:ok, run} = run_plugin(p, %{"plugin" => "texture", "inputs" => %{"object" => "knob"}})

    assert request_volumes(p, run) == [
             %{"id" => "knob_hole", "name" => "Hole", "kind" => "carve"}
           ]

    # The plugin was given the carved knob, and its source carves the hole the same way.
    scene = Scene.load(p)
    assert Scene.get(scene, "knob_hole").parent == "knob_src"
    assert_in_delta mm3(p, "knob"), carved, 0.5
    assert_in_delta mm3(p, "knob_src"), carved, 0.5
    assert Plugins.stale(p, scene) == %{}

    # A carve on the textured knob cuts what Texture made, and stales nothing.
    carve(p, "knob_led", "knob", [15, 15, 7.2])
    assert_in_delta carved - mm3(p, "knob"), 34.8, 1
    assert Plugins.stale(p, Scene.load(p)) == %{}

    assert {:ok, run} = run_plugin(p, %{"plugin" => "grow", "inputs" => %{"object" => "knob"}})

    assert request_volumes(p, run) == [
             %{"id" => "knob_led", "name" => "Hole", "kind" => "carve"},
             %{"id" => "knob_hole", "name" => "Hole", "kind" => "carve"}
           ]

    assert {:ok, _} = run_plugin(p, %{"revert" => "knob"})

    # Moving the carve its source carries changes the source, so the knob is out of date.
    {:ok, _} =
      Scene.update_object(p, "knob_hole", %{"transform" => %{"translate" => [15, 5, 7.2]}})

    {:ok, _} = Assembly.render(p, views: false)
    assert Plugins.stale(p, Scene.load(p)) == %{"knob" => "knob_src changed since texture ran"}

    # When its anchor goes missing, the failure names the knob, not its source.
    {:ok, _} = Scene.update_object(p, "knob_hole", %{"anchor" => "gone"})
    assert {:error, failed} = Assembly.render(p, views: false)
    assert failed["knob_src"] =~ "Hole lost its spot: the knob no longer has a Gone anchor."
    {:ok, _} = Scene.update_object(p, "knob_hole", %{"anchor" => nil})

    # A rerun is given the source's render, which holds only the carve the source carries.
    assert {:ok, rerun} = run_plugin(p, %{"rerun" => "knob"})

    assert request_volumes(p, rerun) == [
             %{"id" => "knob_hole", "name" => "Hole", "kind" => "carve"}
           ]

    scene = Scene.load(p)
    assert Plugins.stale(p, scene) == %{}
    assert %{parent: "knob"} = Scene.get(scene, "knob_led")
    assert_in_delta carved - mm3(p, "knob"), 34.8, 1

    assert {:ok, _} = run_plugin(p, %{"revert" => "knob"})
    scene = Scene.load(p)
    assert Scene.get(scene, "knob").source["type"] == "scad"
    assert %{parent: "knob"} = Scene.get(scene, "knob_hole")
    assert %{parent: "knob"} = Scene.get(scene, "knob_led")
    {:ok, _} = Assembly.render(p, views: false)
    assert_in_delta plain - mm3(p, "knob"), 2 * 34.8, 2

    assert {:ok, _} = run_plugin(p, %{"plugin" => "texture", "inputs" => %{"object" => "knob"}})

    assert {:ok, knob} =
             Scene.update_object(p, "knob", %{
               "source" => %{"type" => "scad", "file" => "knob.scad"}
             })

    assert knob.derived == nil
    scene = Scene.load(p)
    refute Scene.get(scene, "knob_src")
    assert %{parent: "knob"} = Scene.get(scene, "knob_hole")

    # Deleting a textured knob takes the volumes under its source along.
    assert {:ok, _} = run_plugin(p, %{"plugin" => "texture", "inputs" => %{"object" => "knob"}})
    assert Scene.get(Scene.load(p), "knob_hole").parent == "knob_src"
    assert {:ok, removed} = Scene.remove_object(p, "knob")
    assert Enum.sort(removed) == ~w(knob_hole knob_led)
    assert Enum.map(Scene.load(p).objects, & &1.id) == ~w(base screw)
  end

  test "texture over an add keeps the block: its source adds it, a rerun keeps it, and an add after texture joins its result",
       %{project: p} do
    {:ok, _} = Assembly.render(p, views: false)
    plain = mm3(p, "knob")
    add(p, "knob_block", "knob", [5, 5, 9.8])
    added = mm3(p, "knob")
    # A 4 x 4 x 3 block 2.8 mm proud of the top, clear of the screw hole.
    assert_in_delta added - plain, 44.8, 1

    assert {:ok, run} = run_plugin(p, %{"plugin" => "texture", "inputs" => %{"object" => "knob"}})

    assert request_volumes(p, run) == [
             %{"id" => "knob_block", "name" => "Block", "kind" => "add"}
           ]

    # The plugin was given the knob with its block, and its source adds it the same way.
    assert Scene.get(Scene.load(p), "knob_block").parent == "knob_src"
    assert_in_delta mm3(p, "knob"), added, 0.5
    assert_in_delta mm3(p, "knob_src"), added, 0.5

    assert {:ok, rerun} = run_plugin(p, %{"rerun" => "knob"})

    assert request_volumes(p, rerun) == [
             %{"id" => "knob_block", "name" => "Block", "kind" => "add"}
           ]

    assert Scene.get(Scene.load(p), "knob_block").parent == "knob_src"
    assert_in_delta mm3(p, "knob"), added, 0.5

    # An add on the textured knob joins what Texture made, and stales nothing.
    add(p, "knob_lug", "knob", [15, 15, 9.8])
    assert %{parent: "knob"} = Scene.get(Scene.load(p), "knob_lug")
    assert_in_delta mm3(p, "knob") - added, 44.8, 1
    assert Plugins.stale(p, Scene.load(p)) == %{}
  end

  # A block on the knob's top, the add counterpart of carve/4.
  defp add(p, id, parent, at) do
    {:ok, _} =
      Scene.add_objects(p, [
        %{
          "id" => id,
          "name" => "Block",
          "role" => "volume",
          "volume" => %{"kind" => "add"},
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [4, 4, 3]},
          "parent" => parent,
          "transform" => %{"translate" => at}
        }
      ])

    {:ok, _} = Assembly.render(p, views: false)
  end

  test "a carve on split piece 2 survives a split rerun, and revert drops it", %{project: p} do
    assert {:ok, _} = run_plugin(p, %{"plugin" => "split2", "inputs" => %{"object" => "knob"}})
    carve(p, "knob_2_hole", "knob_2", [5, 5, 7.2])

    assert {:ok, rerun} = run_plugin(p, %{"rerun" => "knob"})
    assert rerun["placed"]["added"] == ["knob_2"]
    assert %{parent: "knob_2"} = Scene.get(Scene.load(p), "knob_2_hole")

    assert {:ok, rerun} = run_plugin(p, %{"rerun" => "knob", "params" => %{"pieces" => 1}})
    assert rerun["placed"]["added"] == []
    scene = Scene.load(p)
    refute Scene.get(scene, "knob_2")
    refute Scene.get(scene, "knob_2_hole")

    assert {:ok, _} = run_plugin(p, %{"revert" => "knob"})
    scene = Scene.load(p)
    assert Enum.map(scene.objects, & &1.id) |> Enum.sort() == ~w(base knob screw)
  end

  test "a plan draws the pieces and changes nothing", %{project: p} do
    before = File.read!(Scene.path(p))

    assert {:ok, run} =
             run_plugin(p, %{
               "plugin" => "split2",
               "inputs" => %{"object" => "knob"},
               "plan" => true
             })

    assert run["mode"] == "plan"

    request =
      Jason.decode!(File.read!(Path.join(Clay.Plugins.Runs.dir(p, run["id"]), "request.json")))

    refute Map.has_key?(request["context"], "cut_connectors")
    assert File.regular?(run["preview_path"])
    assert File.read!(Scene.path(p)) == before
    assert Clay.Plugins.Text.run(run) =~ "planned this; nothing changed"
  end

  for missing? <- [false, true] do
    @missing_context missing?
    @tag :cut_context
    test "real cut requests own exact context, missing participant: #{missing?}", %{
      project: p,
      dir: dir
    } do
      File.write!(
        Path.join(dir, "base.scad"),
        "include <.clay/clay.scad>\nclay_anchor(\"pin_a\", [10.123456789, 10, 4]);\nclay_anchor(\"pin_b\", [55, 10, 4]);\ncube([40, 40, 4]);\n"
      )

      File.write!(
        Path.join(dir, "knob.scad"),
        "include <.clay/clay.scad>\nclay_anchor(\"seat\", [1.234567891, 2, 3]);\nclay_anchor(\"top\", [20,20,40]);\ncube([40,40,40]);\n"
      )

      File.write!(
        Path.join(dir, "neighbor.scad"),
        if(@missing_context, do: "cube(5);\n", else: "sphere(r=5, $fn=192);\n")
      )

      File.write!(Path.join(dir, "failed.scad"), "not valid scad {\n")
      scene = Scene.load(p)
      knob = Scene.get(scene, "knob")

      knob = %{
        knob
        | anchor: "pin_*",
          at: "seat",
          transform: %{"translate" => [0.123456789, 0, 0], "rotate" => [11, 22, 33]}
      }

      extra =
        for {id, role} <- [
              {"neighbor", "part"},
              {"table", "context"},
              {"jig", "fixture"},
              {"unused_jig", "fixture"},
              {"test_print", "part"}
            ] do
          Clay.Scene.Object.from_map(%{
            "id" => id,
            "role" => role,
            "source" => %{
              "type" => "scad",
              "file" => if(id == "neighbor", do: "neighbor.scad", else: "base.scad")
            },
            "print" => if(id == "test_print", do: %{"test" => true}, else: nil),
            "transform" => %{"translate" => [100, 0, 0]}
          })
        end

      failed =
        if @missing_context,
          do: [
            Clay.Scene.Object.from_map(%{
              "id" => "failed_part",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "failed.scad"}
            })
          ],
          else: []

      scene = %{
        scene
        | objects:
            Enum.map(scene.objects, &if(&1.id == "knob", do: knob, else: &1)) ++ extra ++ failed,
          joints:
            scene.joints ++
              [
                %{
                  "id" => "jig_hold",
                  "type" => "glue",
                  "a" => "knob",
                  "b" => "jig",
                  "purpose" => "Fixture hold"
                }
              ]
      }

      assert :ok = Scene.save(p, scene)
      before = File.read!(Scene.path(p))

      raw = %{"joint" => "press", "connector" => "none", "cuts" => [%{"axis" => "z", "at" => 20}]}

      assert {:ok, plan} =
               Clay.Plugins.Run.plan(p, %{
                 "plugin" => "split",
                 "inputs" => %{"object" => "knob"},
                 "params" => raw,
                 "plan" => true
               })

      observer = self()

      on_progress = fn stage, _fraction ->
        if String.ends_with?(stage, ": Starting") do
          [id] = File.ls!(Clay.Plugins.Runs.root(p))

          live_request =
            Jason.decode!(File.read!(Path.join(Clay.Plugins.Runs.dir(p, id), "request.json")))

          raw_context = File.read!(live_request["context"]["cut_connectors"]["path"])
          snapshot = Jason.decode!(raw_context)

          geometry =
            Map.new(
              for body <- snapshot["mechanics"]["bodies"],
                  body["status"] == "captured",
                  do: {body["id"], File.read!(body["stl"])}
            )

          send(observer, {:captured_context, live_request, raw_context, geometry})
        end
      end

      result = Clay.Plugins.Run.execute(p, plan, source: :agent, on_progress: on_progress)
      [run] = Clay.Plugins.Runs.list(p)
      run_dir = Clay.Plugins.Runs.dir(p, run["id"])
      assert_receive {:captured_context, request, raw_context, geometry}
      binding = request["context"]["cut_connectors"]
      assert binding["sha256"] == Base.encode16(:crypto.hash(:sha256, raw_context), case: :lower)
      context = Jason.decode!(raw_context)
      assert context["scene"] == Scene.to_map(Scene.load(p))
      assert context["setup"]["printer"]["process"]
      assert context["setup"]["fit"] == request["context"]["fit"]

      assert context["source"]["copies"] ==
               Scene.instance_matrices(scene, "knob", context["anchors"], 0)

      assert length(context["source"]["copies"]) == 2
      assert context["source"]["matrix"] != context["source"]["input_matrix"]
      assert context["source"]["rendered_from"] == "knob"
      bodies = Map.new(context["mechanics"]["bodies"], &{&1["id"], &1})

      assert Map.keys(bodies) |> Enum.sort() ==
               Enum.sort(
                 ~w(base knob screw neighbor table jig) ++
                   if(@missing_context, do: ["failed_part"], else: [])
               )

      assert Enum.all?(bodies, fn {_id, b} -> b["accuracy"] == "exact" end)

      assert bodies["screw"]["copies"] ==
               Scene.instance_matrices(scene, "screw", context["anchors"], 0)

      assert bodies["knob"]["sha256"] == request["inputs"]["object"]["sha256"]
      copied = geometry["neighbor"]
      if !@missing_context, do: assert(byte_size(copied) > 1_000_000)
      File.write!(Assembly.stl_path(p, "neighbor"), "mutated original")
      refute File.exists?(bodies["neighbor"]["stl"])
      assert File.ls!(Project.path(p, "cut_candidates/attempts")) == []
      assert File.read!(Scene.path(p)) == before
      refute context["complete"]

      if @missing_context do
        assert {:error, reason} = result
        assert reason =~ "Cut context incomplete"
        assert bodies["failed_part"]["status"] == "render_failed"
        refute context["geometry_captured"]
        assert File.ls!(Path.join(run_dir, "out")) == []
      else
        assert {:ok, run} = result
        candidate = run["candidate"]
        saved = Jason.decode!(File.read!(Path.join(candidate["dir"], "bundle.json")))
        retained = Enum.find(saved["assets"], &(&1["sha256"] == bodies["neighbor"]["sha256"]))
        assert File.read!(Path.join(candidate["dir"], retained["file"])) == copied
        assessment = run["data"]["connector_development"]
        assert assessment["context"]["status"] == "bound"

        assert Enum.find(assessment["context"]["participants"], &(&1["id"] == "neighbor"))[
                 "triangles"
               ] > 20_000

        refute assessment["ready"]
        refute assessment["production_apply"]
        refute assessment["complete"]
        assert context["geometry_captured"]
      end

      if evidence = System.get_env("CLAY_CUT_CONTEXT_EVIDENCE") do
        File.mkdir_p!(evidence)
        File.cp_r!(run_dir, Path.join(evidence, "host-missing-#{@missing_context}"))
      end
    end
  end

  @tag :cut_context
  test "registered plane defaults preserve legacy choices with unavailable capture", %{
    project: p
  } do
    assert {:ok, plan} =
             Clay.Plugins.Run.plan(p, %{
               "plugin" => "split",
               "inputs" => %{"object" => "knob"},
               "params" => %{"connector" => "none", "cuts" => [%{"axis" => "z", "at" => 5}]},
               "plan" => true
             })

    assert {:ok, run} = Clay.Plugins.Run.execute(p, plan, source: :agent)

    request =
      Jason.decode!(File.read!(Path.join(Clay.Plugins.Runs.dir(p, run["id"]), "request.json")))

    assert request["params"]["joint"] == "glue"
    assert request["context"]["cut_connectors"]
    assert request["context"]["cut_candidate"]["capture"]["status"] == "unavailable"
    assert run["candidate"]["bundle_valid"]
    assert run["data"]["joint"] == "glue"
  end

  @tag :cut_context
  @tag spec: "clay.cut_plans.complete_freshness"
  test "a real candidate is fresh while what it hashed holds, noting what it couldn't hash", %{
    project: p,
    dir: dir
  } do
    # Grow leaves a hidden knob_src, which renders nothing and must add no notice.
    assert {:ok, _} =
             run_plugin(p, %{
               "plugin" => "grow",
               "inputs" => %{"object" => "knob"},
               "params" => %{"factor" => "1.1"}
             })

    snowman!(Path.join(dir, "cut-snow.stl"))
    parts = Path.join(dir, "parts")
    File.mkdir_p!(parts)

    # A part in a subfolder, as OpenSCAD reads it: art.stl resolves next to lid.scad, not to
    # the root's art.stl; the BOSL9 library and the computed name can't be resolved at all.
    File.write!(Path.join(parts, "lid.scad"), """
    include <BOSL9/std.scad>
    use <helper.scad>
    // import("old.stl");
    /* import("gone.stl"); */
    name = "lid-art.stl";
    import(name);
    import("art.stl");
    translate([5, 0, 0]) import(convexity = 4, file = "art2.stl");
    cube(3);
    """)

    File.write!(Path.join(parts, "helper.scad"), "module helper() { cube(1); }\n")

    for name <- ~w(parts/art.stl parts/art2.stl art.stl),
        do: File.write!(Path.join(dir, name), cube_stl(2))

    more =
      Scene.from_map(%{
        "objects" => [
          %{
            "id" => "snow",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => "cut-snow.stl"}
          },
          %{
            "id" => "reference",
            "role" => "reference",
            "source" => %{"type" => "scad", "file" => "base.scad"},
            "transform" => %{"translate" => [12.123456789, 0, 0]}
          },
          %{
            "id" => "loose_jig",
            "role" => "fixture",
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [3, 4, 5]}
          },
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "parts/lid.scad"},
            "transform" => %{"translate" => [80, 0, 0]}
          }
        ]
      })

    scene = Scene.load(p)
    assert :ok = Scene.save(p, %{scene | objects: scene.objects ++ more.objects})

    before = File.read!(Scene.path(p))

    assert {:ok, plan} =
             Clay.Plugins.Run.plan(p, %{
               "plugin" => "curve_split",
               "inputs" => %{"object" => "snow"},
               "params" => %{"joint" => "none", "seeds" => [%{"at" => [0, 0, 30]}]},
               "plan" => true
             })

    assert {:ok, run} = Clay.Plugins.Run.execute(p, plan, source: :agent)
    descriptor = run["candidate"]

    bundle =
      Path.join(descriptor["dir"], "bundle.json")
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("dir", descriptor["dir"])

    assert descriptor["bundle_valid"] and descriptor["capture_status"] == "unavailable"
    capture = bundle["capture"]
    assert capture["items"]["settings_generation"]["status"] == "unavailable"
    assert capture["items"]["request_generation"]["status"] == "unavailable"
    assert capture["items"]["source_render_correspondence"]["status"] == "unavailable"
    assert capture["items"]["coherent_snapshot"]["status"] == "unavailable"
    objects = capture["items"]["participant_geometry"]["identity"]["all_scene_objects"]
    assert Enum.find(objects, &(&1["id"] == "reference"))["matrix"] |> Enum.at(3) == 12.123456789
    assert Enum.find(objects, &(&1["id"] == "loose_jig"))["source_evidence"]["files"] != []
    mechanics = capture["items"]["participant_geometry"]["identity"]["mechanics"]
    refute Enum.any?(mechanics["bodies"], &(&1["id"] in ~w(reference loose_jig)))

    for output <- run["outputs"] do
      relative = Path.relative_to(output["file"], "out")
      retained = Enum.find(bundle["assets"], &(&1["file"] == "outputs/" <> relative))
      present = Path.join(Clay.Plugins.Runs.dir(p, run["id"]), output["file"])
      assert Clay.Plugins.Runs.sha256(present) == retained["sha256"]
      assert File.read!(present) == File.read!(Path.join(descriptor["dir"], retained["file"]))
    end

    assert File.read!(Scene.path(p)) == before
    File.rm_rf!(Clay.Plugins.Runs.dir(p, run["id"]))

    for item <- descriptor["assets"],
        do:
          assert(
            Clay.Plugins.Runs.sha256(Path.join(descriptor["dir"], item["file"])) == item["sha256"]
          )

    assert File.ls!(Project.path(p, "cut_candidates/attempts")) == []

    # The knob's resolved include, the meshes, the screw, the hidden source, lid's helper
    # and both its literal imports are hashed. Only what the plan couldn't hash is noted.
    assert {:ok, notices} = CutConnections.freshness(p, bundle)

    assert notices == [
             %{
               object: "lid",
               source: "BOSL9/std.scad",
               text:
                 "Clay can't confirm BOSL9/std.scad, which lid includes from a library path, " <>
                   "is unchanged since the plan. If it changed, plan again."
             },
             %{
               object: "lid",
               source: "parts/lid.scad",
               text:
                 "Clay can't confirm the files parts/lid.scad imports by a computed name are " <>
                   "unchanged since the plan. If one changed, plan again."
             }
           ]

    # The root's art.stl isn't what lid reads, so a change to it is no change to the cut.
    File.write!(Path.join(dir, "art.stl"), cube_stl(3))
    assert {:ok, ^notices} = CutConnections.freshness(p, bundle)

    # A changed source, dependency, import, library, scene or neighbour's mesh refuses,
    # naming it, and passes once back.
    for {path, field, value} <- [
          {Path.join(dir, "base.scad"), "file", "base.scad"},
          {Path.join(parts, "helper.scad"), "file", "parts/helper.scad"},
          {Path.join(parts, "art.stl"), "file", "parts/art.stl"},
          {Path.join(parts, "art2.stl"), "file", "parts/art2.stl"},
          {Clay.ScadLib.path(p), "file", ".clay/clay.scad"},
          {Scene.path(p), "scene", "the scene"},
          {Assembly.stl_path(p, "lid"), "file",
           Path.relative_to(Assembly.stl_path(p, "lid"), dir)}
        ] do
      bytes = File.read!(path)
      changed = if field == "scene", do: String.replace(bytes, "80", "81"), else: bytes <> "\n"
      assert changed != bytes
      File.write!(path, changed)

      assert {:error,
              %{code: "stale", stage: "freshness", reasons: [%{field: ^field, value: ^value}]}} =
               CutConnections.freshness(p, bundle)

      File.write!(path, bytes)
      assert {:ok, ^notices} = CutConnections.freshness(p, bundle)
    end
  end

  @tag spec: "clay.history.restore_and_undo"
  test "generate copies its .scad into the project as a new part beside the others", %{
    project: p,
    dir: dir
  } do
    assert {:ok, before} = History.checkpoint(p, "Before generating", "user")

    assert {:ok, run} =
             run_plugin(p, %{"plugin" => "boxgen_scad", "params" => %{"size" => [30, 20, 10]}})

    assert run["placed"]["added"] == ["box"]
    assert File.regular?(Path.join(dir, "box.scad"))
    box = Scene.get(Scene.load(p), "box")
    assert box.source == %{"type" => "scad", "file" => "box.scad", "defines" => %{}}
    # 20 mm to the +X side of the base, which reaches x = 40.
    assert [60.0, 0, 0] = box.transform["translate"]

    parent = self()
    manifest = Clay.Plugins.Registry.catalog().plugins["boxgen_scad"]

    outputs =
      Enum.map(run["outputs"], fn output ->
        output |> Map.put("file", Path.basename(output["file"])) |> Map.put("id", "box")
      end)

    result = %{"outputs" => outputs}
    context = %{run: run["id"], mode: "new", input: nil, previous: nil, numbers: %{}}

    History.hold(p, "user", fn _save ->
      placer =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :place ->
                 placed = Clay.Plugins.Place.place(p, manifest, result, context)
                 send(parent, {:placed, placed})
             end
           end}
        )

      :erlang.trace(placer, true, [:send])
      send(placer, :place)

      assert_receive {:trace, ^placer, :send,
                      {:"$gen_call", _, {:set_lock, {{History, ^dir}, ^placer}}}, _},
                     10_000

      :erlang.trace(placer, false, [:send])
      refute File.exists?(Path.join(dir, "box_2.scad"))
      refute Scene.get(Scene.load(p), "box_2")
    end)

    assert_receive {:placed, {:ok, _}}, 10_000
    assert File.regular?(Path.join(dir, "box_2.scad"))

    assert {:ok, _} = History.restore(p, before["n"])
    refute Scene.get(Scene.load(p), "box")
    refute File.exists?(Path.join(dir, "box.scad"))
    refute File.exists?(Path.join(dir, "box_2.scad"))
  end

  test "a generated part replaces a new project's untouched starter box", %{dir: dir} do
    p = %Project{slug: "zt_plugins_starter", dir: dir, title: "Starter", main: "starter.scad"}
    File.write!(Path.join(dir, "starter.scad"), Clay.Projects.starter_scad("Starter"))
    File.rm!(Scene.path(p))

    assert {:ok, _} = run_plugin(p, %{"plugin" => "boxgen_scad"})
    assert Enum.map(Scene.load(p).objects, & &1.id) == ["box"]

    # One the user changed is a design, and stays.
    File.write!(Path.join(dir, "starter.scad"), "cube(5);\n")
    File.rm!(Scene.path(p))
    assert {:ok, _} = run_plugin(p, %{"plugin" => "boxgen_scad"})
    assert "main" in Enum.map(Scene.load(p).objects, & &1.id)
  end

  test "rerun on a generated part remakes it in place, where it was put", %{project: p, dir: dir} do
    assert {:ok, initial} = run_plugin(p, %{"plugin" => "boxgen_scad"})

    {:ok, _} =
      Scene.change(p, fn scene ->
        box = Scene.get(scene, "box")

        moved = %{
          box
          | parent: "base",
            transform: %{"translate" => [5, 5, 4], "rotate" => [0, 0, 90]}
        }

        {:ok,
         %{scene | objects: Enum.map(scene.objects, &if(&1.id == "box", do: moved, else: &1))},
         :ok}
      end)

    outside = dir <> "-outside"
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)
    [copy] = initial["placed"]["files"]
    victims = [Path.join(outside, "thesis.docx"), Path.join(outside, "part.scad")]
    for v <- victims, do: File.write!(v, "keep")
    File.write!(Path.join(dir, "notes.txt"), "keep")
    File.ln_s!(Path.join(outside, "part.scad"), Path.join(dir, "linked.scad"))

    # What an agent can write into the run it wants rerun.
    forged =
      put_in(initial, ["placed", "files"], [
        copy,
        "../#{Path.basename(outside)}/thesis.docx",
        Path.join(outside, "part.scad"),
        "../../#{Path.basename(Path.dirname(dir))}/#{Path.basename(outside)}/part.scad",
        "notes.txt",
        "linked.scad",
        %{"evil" => true}
      ])

    Clay.Plugins.Runs.write(p, forged)

    assert {:ok, run} =
             run_plugin(p, %{"rerun" => "box", "params" => %{"size" => [12, 12, 12]}})

    assert run["placed"]["added"] == ["box"]
    scene = Scene.load(p)
    assert [_] = Enum.filter(scene.objects, &String.starts_with?(&1.id, "box"))
    box = Scene.get(scene, "box")
    assert box.parent == "base"
    assert box.transform == %{"translate" => [5, 5, 4], "rotate" => [0, 0, 90]}
    assert File.read!(Path.join(dir, box.source["file"])) =~ "w = 12;"
    # The replaced run's copy is gone once the new one renders.
    assert File.ls!(dir) |> Enum.filter(&String.starts_with?(&1, "box")) == [box.source["file"]]

    for v <- victims, do: assert(File.read!(v) == "keep")
    assert File.read!(Path.join(dir, "notes.txt")) == "keep"
    assert File.lstat!(Path.join(dir, "linked.scad")).type == :symlink

    assert {:error, msg} = run_plugin(p, %{"revert" => "box"})
    assert msg =~ "remove_object"
  end

  test "a scad output that doesn't render is taken out and the run is rejected", %{
    project: p,
    dir: dir
  } do
    before = File.read!(Scene.path(p))

    assert {:error, msg} =
             run_plugin(p, %{"plugin" => "boxgen_scad", "params" => %{"broken" => true}})

    assert msg =~ "boxgen_scad's output was rejected"
    assert msg =~ "Nothing changed."
    assert File.read!(Scene.path(p)) == before
    refute File.exists?(Path.join(dir, "box.scad"))
  end

  test "a rejected mesh leaves the scene untouched", %{project: p} do
    before = File.read!(Scene.path(p))

    assert {:error, open} =
             run_plugin(p, %{
               "plugin" => "crash",
               "inputs" => %{"object" => "knob"},
               "params" => %{"mode" => "open"}
             })

    assert open =~ "out.stl isn't closed (3 open edges)"

    assert {:error, far} =
             run_plugin(p, %{
               "plugin" => "crash",
               "inputs" => %{"object" => "knob"},
               "params" => %{"mode" => "far"}
             })

    assert far =~ "past knob's box"

    assert File.read!(Scene.path(p)) == before
    assert [%{"status" => "rejected"}, %{"status" => "rejected"}] = Plugins.runs(p)
  end

  test "an analyze run reports and makes no revision", %{project: p} do
    History.checkpoint(p, "Start", "user")
    revisions = length(History.list(p))

    assert {:ok, run} =
             run_plugin(p, %{"plugin" => "measure", "inputs" => %{"object" => "knob"}})

    assert run["summary"] == "knob is 20 x 20 x 10 mm."
    assert run["data"]["fit_slip"] == 0.2
    assert run["revision"] == nil
    assert length(History.list(p)) == revisions
  end

  @tag spec: "clay.studio_cues.per_object"
  test "an export extra updates the parts without starting a new viewer sweep", %{project: p} do
    assert {:ok, initial} = Assembly.render(p, views: false, broadcast: false)

    assert {:ok, run} =
             run_plugin(p, %{
               "plugin" => "tag",
               "inputs" => %{"objects" => ["knob", "base"]},
               "params" => %{"note" => "hi"}
             })

    %{"version" => final_version} = Assembly.manifest(p)
    assert_received {:viewer, :scene, %{"version" => inputs_version, "objects" => inputs}}
    refute inputs_version == final_version
    assert_received {:viewer, :scene, %{"version" => ^final_version, "objects" => settled}}
    parts = fn objects -> Enum.map(objects, &{&1["id"], &1["h"]}) end
    assert parts.(inputs) == parts.(initial.manifest["objects"])
    assert parts.(settled) == parts.(inputs)
    refute_received {:rendering, :started}
    refute_received {:viewer, :scene, _}
    scene = Scene.load(p)
    assert Scene.get(scene, "knob").print["extras"] == %{"tag" => %{"note" => "hi"}}

    assert [
             %{
               plugin: "tag",
               objects: %{"knob" => %{"note" => "hi"}, "base" => %{"note" => "hi"}},
               command: [_ | _]
             }
           ] = Plugins.export_hooks(scene)

    assert Clay.Plugins.Text.run(run) =~ "set print extras on base, knob"

    assert Plugins.extras_errors(%{"tag" => %{"note" => 3}}) == [
             ~s(print.extras.tag.note: 3 isn't a string)
           ]
  end

  # The snowman's two unioned spheres, written by clay-py to `path`.
  defp snowman!(path) do
    code = """
    import sys, manifold3d as mf, numpy as np, trimesh
    solid = mf.Manifold.sphere(10, 48).translate([0,0,10]) + mf.Manifold.sphere(6,48).translate([0,0,24])
    mesh = solid.to_mesh64()
    trimesh.Trimesh(np.asarray(mesh.vert_properties)[:,:3], np.asarray(mesh.tri_verts), process=False).export(sys.argv[1])
    """

    {_, 0} =
      System.cmd(
        "uv",
        [
          "run",
          "--offline",
          "--quiet",
          "--frozen",
          "--project",
          Application.fetch_env!(:clay, :py_project),
          "python",
          "-c",
          code,
          path
        ],
        stderr_to_stdout: true
      )
  end

  # An ASCII STL cube with sides `s` mm, its corner at the origin.
  defp cube_stl(s) do
    v = fn i -> for bit <- [1, 2, 4], do: if(Bitwise.band(i, bit) > 0, do: s, else: 0) end

    faces =
      for [a, b, c, d] <- [
            [0, 2, 3, 1],
            [4, 5, 7, 6],
            [0, 1, 5, 4],
            [2, 6, 7, 3],
            [0, 4, 6, 2],
            [1, 3, 7, 5]
          ],
          tri <- [[a, b, c], [a, c, d]] do
        corners = Enum.map_join(tri, "\n", fn i -> "vertex " <> Enum.join(v.(i), " ") end)
        "facet normal 0 0 0\nouter loop\n#{corners}\nendloop\nendfacet"
      end

    "solid cube\n" <> Enum.join(faces, "\n") <> "\nendsolid cube\n"
  end
end
