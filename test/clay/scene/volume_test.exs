defmodule Clay.Scene.VolumeTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Mechanics, Project, Scene, Studio}
  alias Clay.Assembly.Look
  alias Clay.Mechanics.{Joints, Spec}
  alias Clay.Plugins.Run
  alias Clay.Scene.{Object, Volume}

  # A scene.json as builds before volumes wrote it.
  @old_scene """
  {
    "version": 1,
    "objects": [
      {
        "id": "stand",
        "name": "Stand",
        "role": "part",
        "source": {
          "type": "scad",
          "file": "stand.scad",
          "defines": {
            "h": 20
          }
        },
        "parent": null,
        "anchor": null,
        "transform": {
          "translate": [0, 0, 0],
          "rotate": [0, 0, 0]
        },
        "color": "#f59e0b",
        "visible": true,
        "print": {
          "material": "pla"
        }
      },
      {
        "id": "tape",
        "name": "Tape",
        "role": "fixture",
        "source": {
          "type": "mesh",
          "file": "tape.stl"
        },
        "parent": "stand",
        "anchor": "pocket",
        "transform": {
          "translate": [0, 0, 2.4],
          "rotate": [0, 0, 0]
        },
        "clearance": 0.4,
        "color": "#60a5fa",
        "visible": true
      },
      {
        "id": "screw",
        "name": "M3 x 12 mm socket head cap screw",
        "role": "hardware",
        "source": {
          "type": "hardware",
          "item": "m3_shcs",
          "length": 12
        },
        "parent": "stand",
        "anchor": null,
        "transform": {
          "translate": [0, 0, 0],
          "rotate": [0, 0, 0]
        },
        "color": "#cbd5e1",
        "visible": true,
        "holes": {
          "stand": "clearance"
        }
      },
      {
        "id": "pin",
        "name": "Pin",
        "role": "part",
        "source": {
          "type": "primitive",
          "shape": "cylinder",
          "d": 6,
          "h": 3.2
        },
        "parent": "stand",
        "anchor": null,
        "transform": {
          "translate": [0, 0, -0.2],
          "rotate": [0, 0, 90]
        },
        "color": "#10b981",
        "visible": true
      }
    ],
    "joints": [
      {
        "id": "pin_fix",
        "type": "glue",
        "a": "pin",
        "b": "stand",
        "purpose": "The pin is glued into the stand."
      }
    ]
  }
  """

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-volume-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "stand.scad"), "cube(20);\n")
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{project: %Project{slug: "zt_volume_test", dir: dir, title: "Stand"}}
  end

  defp stand(extra \\ %{}) do
    Map.merge(
      %{
        "id" => "stand",
        "name" => "Stand",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "stand.scad"}
      },
      extra
    )
  end

  defp hole(extra \\ %{}) do
    Map.merge(
      %{
        "id" => "stand_hole",
        "name" => "Hole",
        "role" => "volume",
        "volume" => %{"kind" => "carve"},
        "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 6, "h" => 3.2},
        "parent" => "stand",
        "transform" => %{"translate" => [0, 0, -0.2]}
      },
      extra
    )
  end

  defp fixture(id, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      },
      extra
    )
  end

  defp scene(objects), do: %Scene{objects: Enum.map(objects, &Object.from_map/1)}

  defp errors(objects) when is_list(objects), do: errors(scene(objects))

  defp errors(%Scene{} = scene) do
    case Scene.validate(scene) do
      :ok -> []
      {:error, msg} -> String.split(msg, "; ")
    end
  end

  defp refused(objects_or_scene, message), do: assert(message in errors(objects_or_scene))

  defp made_by(plugin) do
    [
      fixture("stand_src", %{"role" => "source"}),
      stand(%{"derived" => %{"from" => "stand_src", "plugin" => plugin, "run" => "r1"}})
    ]
  end

  defp put!(project, objects) do
    {:ok, objects} = Scene.add_objects(project, objects)
    objects
  end

  describe "validation" do
    test "a carve on a printed part is valid, at its exact size or with any fit, and so is an add" do
      assert errors([stand(), hole()]) == []

      for fit <- ~w(press slip free) do
        assert errors([stand(), hole(%{"volume" => %{"kind" => "carve", "fit" => fit}})]) == []
      end

      assert errors([stand(), hole(%{"volume" => %{"kind" => "add"}})]) == []

      for source <- [
            %{"type" => "primitive", "shape" => "box", "size" => [4, 4, 4]},
            %{"type" => "primitive", "shape" => "sphere", "d" => 5}
          ] do
        assert errors([stand(), hole(%{"source" => source})]) == []
      end
    end

    test "only a volume takes the volume map, and a volume needs one this build applies" do
      refused(
        [stand(%{"volume" => %{"kind" => "carve"}})],
        "stand: only volumes (role volume) take volume"
      )

      refused(
        [stand(%{"id" => nil, "volume" => %{"kind" => "carve"}})],
        "nil: only volumes (role volume) take volume"
      )

      needs = ~s(stand_hole: a volume needs volume: {"kind": "carve"} or another kind)
      refused([stand(), Map.delete(hole(), "volume")], needs)
      refused([stand(), hole(%{"volume" => "carve"})], needs)

      assert Volume.kinds() == ["carve", "add", "settings", "supports", "no_supports"]

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "bogus"}})],
        "stand_hole: volume.kind must be one of carve, add, settings, supports, no_supports"
      )

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "add", "fit" => "slip"}})],
        "stand_hole: only a carve takes fit"
      )

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "add", "settings" => %{}}})],
        "stand_hole: only a settings volume takes settings"
      )

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "carve", "fit" => "tight"}})],
        "stand_hole: volume.fit must be press, slip or free"
      )

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "carve", "settings" => %{"wall_loops" => 6}}})],
        "stand_hole: only a settings volume takes settings"
      )

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "carve", "extra" => 1}})],
        "stand_hole: volume doesn't take extra (kind, fit)"
      )
    end

    test "settings, supports and no_supports validate allowlisted keys, ranges and object-only refusals" do
      stronger = Volume.presets()["stronger"]

      assert errors([
               stand(),
               hole(%{"volume" => %{"kind" => "settings", "settings" => stronger}})
             ]) ==
               []

      assert errors([stand(), hole(%{"volume" => %{"kind" => "supports"}})]) == []
      assert errors([stand(), hole(%{"volume" => %{"kind" => "no_supports"}})]) == []

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "settings"}})],
        "stand_hole: volume.settings needs at least one of bottom_shell_layers, sparse_infill_density, sparse_infill_pattern, top_shell_layers, wall_loops"
      )

      refused(
        [stand(), hole(%{"volume" => %{"kind" => "settings", "settings" => %{}}})],
        "stand_hole: volume.settings needs at least one of bottom_shell_layers, sparse_infill_density, sparse_infill_pattern, top_shell_layers, wall_loops"
      )

      refused(
        [
          stand(),
          hole(%{
            "volume" => %{"kind" => "settings", "settings" => %{"seam_position" => "aligned"}}
          })
        ],
        "stand_hole: volume.settings doesn't take seam_position: that setting is for the whole part"
      )

      refused(
        [
          stand(),
          hole(%{"volume" => %{"kind" => "settings", "settings" => %{"enable_support" => "1"}}})
        ],
        "stand_hole: volume.settings doesn't take enable_support: that setting is for the whole part"
      )

      refused(
        [
          stand(),
          hole(%{"volume" => %{"kind" => "settings", "settings" => %{"foo" => 1}}})
        ],
        "stand_hole: volume.settings doesn't take foo (it takes bottom_shell_layers, sparse_infill_density, sparse_infill_pattern, top_shell_layers, wall_loops)"
      )

      refused(
        [
          stand(),
          hole(%{"volume" => %{"kind" => "settings", "settings" => %{"wall_loops" => 0}}})
        ],
        "stand_hole: volume.settings.wall_loops must be a whole number from 1 to 20"
      )

      refused(
        [
          stand(),
          hole(%{"volume" => %{"kind" => "settings", "settings" => %{"wall_loops" => 2.5}}})
        ],
        "stand_hole: volume.settings.wall_loops must be a whole number from 1 to 20"
      )

      refused(
        [
          stand(),
          hole(%{
            "volume" => %{"kind" => "settings", "settings" => %{"sparse_infill_density" => 101}}
          })
        ],
        "stand_hole: volume.settings.sparse_infill_density must be a number from 0 to 100"
      )

      refused(
        [
          stand(),
          hole(%{
            "volume" => %{
              "kind" => "settings",
              "settings" => %{"sparse_infill_pattern" => "spiral"}
            }
          })
        ],
        "stand_hole: volume.settings.sparse_infill_pattern must be one of crosshatch, grid, gyroid, cubic, adaptivecubic, honeycomb, 3dhoneycomb, triangles, zig-zag, lightning"
      )

      refused(
        [
          stand(),
          hole(%{"volume" => %{"kind" => "supports", "fit" => "slip"}})
        ],
        "stand_hole: only a carve takes fit"
      )

      refused(
        [
          stand(),
          hole(%{"volume" => %{"kind" => "no_supports", "settings" => %{"wall_loops" => 4}}})
        ],
        "stand_hole: only a settings volume takes settings"
      )
    end

    test "zone presets recognize equality and format Bambu metadata strings" do
      assert Volume.preset(Volume.presets()["stronger"]) == "stronger"
      assert Volume.preset(Volume.presets()["solid"]) == "solid"
      assert Volume.preset(Volume.presets()["lighter"]) == "lighter"
      assert Volume.preset(%{"wall_loops" => 4, "sparse_infill_density" => 40}) == "custom"

      assert Volume.format_settings(Volume.presets()["stronger"]) == %{
               "wall_loops" => "6",
               "top_shell_layers" => "6",
               "bottom_shell_layers" => "5",
               "sparse_infill_density" => "30%",
               "sparse_infill_pattern" => "gyroid"
             }

      assert Volume.format_settings(%{"sparse_infill_density" => 100}) == %{
               "sparse_infill_density" => "100%"
             }
    end

    test "a volume changes one printed part, or the plugin's source the part was made from" do
      refused(
        [stand(), hole(%{"parent" => nil})],
        "stand_hole: a volume needs a parent: the part it changes"
      )

      assert errors([stand(), hole(%{"parent" => "stnd"})]) ==
               [~s(stand_hole: parent "stnd" doesn't exist)]

      refused(
        [fixture("tape"), hole(%{"parent" => "tape"})],
        "stand_hole: a volume's parent must be a printed part (tape is a fixture)"
      )

      refused(
        [fixture("wall", %{"role" => "context"}), hole(%{"parent" => "wall"})],
        "stand_hole: a volume's parent must be a printed part (wall is context)"
      )

      assert errors(made_by("grow") ++ [hole()]) == []
      assert errors(made_by("grow") ++ [hole(%{"parent" => "stand_src"})]) == []

      # An add changes geometry like a carve, so it may sit on either too.
      add = %{"volume" => %{"kind" => "add"}}
      assert errors(made_by("grow") ++ [hole(add)]) == []
      assert errors(made_by("grow") ++ [hole(Map.put(add, "parent", "stand_src"))]) == []

      # Only what changes geometry carves a source.
      on_source =
        "stand_hole: a volume's parent must be a printed part (stand_src is a plugin's source)"

      refused(
        made_by("grow") ++ [hole(%{"parent" => "stand_src", "volume" => %{"kind" => "settings"}})],
        on_source
      )

      refused(
        made_by("grow") ++ [Map.delete(hole(%{"parent" => "stand_src"}), "volume")],
        on_source
      )

      # A source carves only for a printed part.
      refused(
        [
          fixture("tape_src", %{"role" => "source"}),
          fixture("tape", %{
            "derived" => %{"from" => "tape_src", "plugin" => "grow", "run" => "r1"}
          }),
          hole(%{"parent" => "tape_src"})
        ],
        "stand_hole: a volume's parent must be a printed part (tape_src is a plugin's source)"
      )

      refused(
        [fixture("stand_src", %{"role" => "source"}), hole(%{"parent" => "stand_src"})],
        "stand_hole: a volume's parent must be a printed part (stand_src is a plugin's source)"
      )
    end

    test "a volume is a primitive that moves with its part, always acts and takes its role's colour" do
      refused(
        [stand(), hole(%{"source" => %{"type" => "scad", "file" => "stand.scad"}})],
        "stand_hole: a volume is a primitive box, cylinder or sphere"
      )

      for {key, value} <- [
            {"at", "top"},
            {"motion", %{"path" => [%{"translate" => [0, 0, 5]}]}},
            {"clearance", 0.2},
            {"holes", %{"stand" => "clearance"}},
            {"tolerance", 0.1},
            {"print", %{"material" => "pla"}},
            {"laser", %{"material" => "basswood_3"}},
            {"derived", %{"from" => "stand", "plugin" => "grow", "run" => "r1"}}
          ] do
        refused(
          [stand(), hole(%{key => value})],
          "stand_hole: a volume moves with its part and takes no at, motion, clearance, holes, tolerance, print, laser or derived"
        )
      end

      refused(
        [stand(), hole(%{"visible" => false})],
        "stand_hole: a volume always acts on its part, so it can't be hidden: delete it instead"
      )

      refused(
        [stand(), hole(%{"color" => "#ff0000"})],
        "stand_hole: a volume's colour comes from what it does"
      )

      assert errors([stand(), hole(%{"color" => "#A1A1AA"})]) == []

      refused(
        [stand(), hole(%{"anchor" => "magnet_*"})],
        "stand_hole: a volume can't use a glob anchor (magnet_*) yet: pin one volume to one anchor"
      )
    end

    test "nothing is pinned to a volume" do
      refused(
        [stand(), hole(), fixture("tape", %{"parent" => "stand_hole"})],
        "tape: nothing can be pinned to a volume: pin it to stand"
      )
    end
  end

  test "a volume draws in its role's colour, and the pickable roles leave volume out" do
    obj = Object.from_map(hole())
    assert obj.color == "#a1a1aa"
    assert Object.shown_color(obj) == "#5f5a55"

    assert "volume" in Object.roles()
    assert Object.pickable_roles() == ~w(part fixture context reference hardware)
  end

  test "a laser part takes no volume, and a part with volumes can't be laser cut", %{
    project: project
  } do
    assert {:error, msg} =
             Scene.add_objects(project, [
               stand(%{"laser" => %{"material" => "basswood_3"}}),
               hole()
             ])

    assert msg =~
             "stand_hole: stand is laser cut, so volumes can't change it: change its 2D drawing"

    put!(project, [stand(), hole()])

    assert {:error, msg} =
             Scene.update_object(project, "stand", %{"laser" => %{"material" => "basswood_3"}})

    assert msg =~ "stand: has volumes (stand_hole), so it can't be laser cut: remove them first"
  end

  test "a joint can't end on a volume: its part joins", %{project: project} do
    put!(project, [stand(), hole(), stand(%{"id" => "base", "name" => "Base"})])

    for {a, b} <- [{"stand_hole", "base"}, {"base", "stand_hole"}] do
      assert {:error, msg} =
               Joints.put(project, %{
                 "id" => "fix",
                 "type" => "glue",
                 "a" => a,
                 "b" => b,
                 "purpose" => "The stand is glued to the base."
               })

      assert msg =~ "fix: stand_hole is a volume on stand: join stand"
    end

    loose = scene([stand(), hole(%{"parent" => nil})])

    refused(
      %{
        loose
        | joints: [%{"id" => "fix", "type" => "glue", "a" => "stand_hole", "b" => "stand"}]
      },
      "fix: stand_hole is a volume: join the part it changes"
    )
  end

  describe "changes" do
    test "update_object merges the volume map key by key", %{project: project} do
      put!(project, [stand(), hole(%{"volume" => %{"kind" => "carve", "fit" => "slip"}})])

      assert {:ok, %Object{volume: %{"kind" => "carve", "fit" => "press"}}} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"fit" => "press"}})

      assert {:ok, %Object{volume: %{"kind" => "carve"} = exact}} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"fit" => nil}})

      refute Map.has_key?(exact, "fit")

      assert {:ok, _} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"fit" => "slip"}})

      # A carve made an add loses its fit, which only a carve takes.
      assert {:ok, %Object{volume: %{"kind" => "add"} = add}} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"kind" => "add"}})

      refute Map.has_key?(add, "fit")

      assert {:error, msg} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"kind" => "bogus"}})

      assert msg =~ "volume.kind must be one of carve, add, settings, supports, no_supports"

      # Switching to settings, editing keys individually, switching presets, and leaving settings.
      assert {:ok, %Object{volume: %{"kind" => "settings", "settings" => %{"wall_loops" => 6}}}} =
               Scene.update_object(project, "stand_hole", %{
                 "volume" => %{"kind" => "settings", "settings" => %{"wall_loops" => 6}}
               })

      assert {:ok,
              %Object{
                volume: %{
                  "kind" => "settings",
                  "settings" => %{"wall_loops" => 6, "sparse_infill_density" => 40}
                }
              }} =
               Scene.update_object(project, "stand_hole", %{
                 "volume" => %{"settings" => %{"sparse_infill_density" => 40}}
               })

      # Switching to Solid preset drops earlier keys set to nil.
      assert {:ok,
              %Object{
                volume: %{
                  "kind" => "settings",
                  "settings" => %{"sparse_infill_density" => 100}
                }
              }} =
               Scene.update_object(project, "stand_hole", %{
                 "volume" => %{"settings" => Volume.preset_settings("solid")}
               })

      # Switching from settings to supports drops settings.
      assert {:ok, %Object{volume: %{"kind" => "supports"} = sup}} =
               Scene.update_object(project, "stand_hole", %{"volume" => %{"kind" => "supports"}})

      refute Map.has_key?(sup, "settings")
    end

    test "a new kind starts over from the keys it takes" do
      assert Volume.merge(%{"kind" => "carve", "fit" => "slip"}, %{"kind" => "add"}) ==
               %{"kind" => "add"}

      assert Volume.merge(%{"kind" => "carve"}, %{"kind" => "add", "fit" => "press"}) ==
               %{"kind" => "add"}

      assert Volume.merge(nil, %{"kind" => "carve", "fit" => "free"}) ==
               %{"kind" => "carve", "fit" => "free"}
    end

    test "nothing becomes a volume or stops being one", %{project: project} do
      put!(project, [stand(), hole()])
      refusal = {:error, "a volume can't change role: make a new one instead"}

      assert Scene.update_object(project, "stand_hole", %{"role" => "part"}) == refusal
      assert Scene.update_object(project, "stand", %{"role" => "volume"}) == refusal

      assert {:ok, %Object{role: "volume", name: "LED hole"}} =
               Scene.update_object(project, "stand_hole", %{
                 "role" => "volume",
                 "name" => "LED hole"
               })
    end
  end

  describe "scene.json" do
    test "writes the volume map right after the role and reads it back", %{project: project} do
      [_stand, hole] =
        put!(project, [
          stand(),
          hole(%{"anchor" => "base", "volume" => %{"fit" => "slip", "kind" => "carve"}})
        ])

      json = File.read!(Scene.path(project))

      %Jason.OrderedObject{values: [_version, {"objects", [_, saved]}]} =
        Jason.decode!(json, objects: :ordered_objects)

      assert saved.values |> Enum.take(4) |> Enum.map(&elem(&1, 0)) == ~w(id name role volume)
      assert %Jason.OrderedObject{values: [{"kind", "carve"}, {"fit", "slip"}]} = saved["volume"]

      assert {:ok, scene} = Scene.read(project)
      assert Scene.get(scene, "stand_hole") == hole
      assert :ok = Scene.save(project, scene)
      assert File.read!(Scene.path(project)) == json
    end

    test "an old scene.json with no volumes loads and saves byte for byte", %{project: project} do
      File.write!(Scene.path(project), @old_scene)

      assert {:ok, scene} = Scene.read(project)
      assert Enum.all?(scene.objects, &is_nil(&1.volume))
      assert :ok = Scene.save(project, scene)
      assert File.read!(Scene.path(project)) == @old_scene
    end
  end

  describe "plugins" do
    test "a plugin takes a part with volumes, never a volume", %{project: project} do
      put!(project, [stand(), hole()])
      run = &Run.plan(project, %{"plugin" => "grow", "inputs" => %{"object" => &1}})

      assert {:ok, _plan} = run.("stand")
      assert {:error, msg} = run.("stand_hole")
      assert msg =~ "inputs.object: stand_hole is volume; a plugin takes parts"
    end
  end

  describe "queries" do
    test "on/2 lists a part's volumes in scene order, and of/2 names the part a volume changes" do
      scene =
        scene(
          made_by("grow") ++
            [
              hole(),
              fixture("tape", %{"parent" => "stand"}),
              hole(%{"id" => "stand_hole_2", "parent" => "stand_src"}),
              hole(%{"id" => "stand_hole_3"})
            ]
        )

      assert scene |> Volume.on("stand") |> Enum.map(& &1.id) == ~w(stand_hole stand_hole_3)
      assert Volume.of(scene, Scene.get(scene, "stand_hole")) == "stand"
      assert Volume.of(scene, Scene.get(scene, "stand_hole_2")) == "stand"
      assert Volume.of(scene, Object.from_map(hole(%{"parent" => "gone"}))) == "gone"
    end
  end

  describe "lifecycle" do
    test "removing a part removes its volumes, while its other children keep their place", %{
      project: project
    } do
      put!(project, [
        stand(%{"transform" => %{"translate" => [5, 0, 0]}}),
        hole(),
        hole(%{"id" => "stand_hole_2"}),
        fixture("tape", %{"parent" => "stand", "transform" => %{"translate" => [1, 2, 3]}})
      ])

      assert {:ok, ~w(stand_hole stand_hole_2)} = Scene.remove_object(project, "stand")
      assert [%Object{id: "tape", parent: nil} = tape] = Scene.load(project).objects
      assert tape.transform["translate"] == [6.0, 2.0, 3.0]
    end

    test "removing a part a plugin made removes the volumes its sources carve, but not a source another piece uses",
         %{project: project} do
      made =
        made_by("split2") ++
          [
            hole(),
            hole(%{"id" => "stand_hole_2", "parent" => "stand_src"}),
            stand(%{
              "id" => "stand_2",
              "parent" => "stand",
              "derived" => %{"from" => "stand_src", "plugin" => "split2", "run" => "r1"}
            })
          ]

      put!(project, made)

      # Piece 2 still uses the source, so it stays with what it carves.
      assert {:ok, ["stand_hole"]} = Scene.remove_object(project, "stand")

      assert project |> Scene.load() |> Map.fetch!(:objects) |> Enum.map(& &1.id) |> Enum.sort() ==
               ~w(stand_2 stand_hole_2 stand_src)

      # The last part made from it takes the source and its volumes along.
      assert {:ok, ["stand_hole_2"]} = Scene.remove_object(project, "stand_2")
      assert Scene.load(project).objects == []
    end

    test "a copy of a part brings its volumes, under fresh ids and pinned to the copy" do
      scene =
        scene([
          stand(),
          hole(%{"anchor" => "base", "volume" => %{"kind" => "carve", "fit" => "slip"}}),
          hole(%{"id" => "led"}),
          fixture("stand_2_hole"),
          fixture("tape", %{"parent" => "stand"})
        ])

      assert [copy, hole, led] =
               Studio.copy_family(scene, Scene.get(scene, "stand"), "stand_2", [20, 20, 20])

      assert copy == Studio.copy_attrs(Scene.get(scene, "stand"), "stand_2", [20, 20, 20])

      assert %{
               "id" => "stand_2_hole_2",
               "parent" => "stand_2",
               "anchor" => "base",
               "volume" => %{"kind" => "carve", "fit" => "slip"},
               "transform" => %{"translate" => [0, 0, -0.2]}
             } = hole

      assert %{"id" => "stand_2_led", "parent" => "stand_2", "name" => "Hole"} = led

      assert [only] = Studio.copy_family(scene, Scene.get(scene, "tape"), "tape_2", nil)
      assert only["id"] == "tape_2"
    end
  end

  describe "changes/2" do
    test "says once what changed in each carve since the last bake, flags first" do
      scene =
        scene([
          stand(),
          hole(),
          hole(%{
            "id" => "pin",
            "source" => %{"type" => "primitive", "shape" => "sphere", "d" => 2}
          })
        ])

      say = fn changed -> Volume.changes(scene, changed) end
      change = &%{"id" => &1, "field" => &2, "was" => &3, "now" => &4}

      # Two settle rounds' changes, one after the other.
      assert say.([
               change.("stand_hole", "removed_mm3", 84.44, 40.0),
               change.("pin", "removed_mm3", 4.2, 0.5),
               change.("stand_hole", "sealed", false, true)
             ]) == [
               "pin now removes 0.5 mm³ (was 4.2 mm³)",
               "stand_hole is now sealed inside the Stand (was open): it prints as a hidden hollow, and now removes 40.0 mm³ (was 84.4 mm³)"
             ]

      # A field that moves in both rounds says where it started and where it settled,
      assert say.([
               change.("stand_hole", "removed_mm3", 84.44, 60.0),
               change.("stand_hole", "removed_mm3", 60.0, 40.0)
             ]) == ["stand_hole now removes 40.0 mm³ (was 84.4 mm³)"]

      # and nothing when it settles back where it was.
      assert say.([
               change.("stand_hole", "sealed", false, true),
               change.("stand_hole", "removed_mm3", 84.44, 60.0),
               change.("stand_hole", "sealed", true, false),
               change.("stand_hole", "removed_mm3", 60.0, 84.443)
             ]) == []

      assert say.([change.("stand_hole", "sealed", true, false)]) ==
               ["stand_hole now reaches the Stand's surface (was sealed inside)"]

      assert say.([change.("stand_hole", "already", false, true)]) ==
               [
                 "stand_hole is now over a hole the Stand already has: it only makes it bigger by its fit"
               ]

      assert say.([change.("stand_hole", "already", true, false)]) ==
               ["stand_hole is no longer over a hole the Stand already has"]

      # A d 2 sphere is 4.2 mm³, so 0.5 mm³ is something and 0.05 mm³ nothing.
      assert say.([change.("pin", "removed_mm3", 4.2, 0.5)]) ==
               ["pin now removes 0.5 mm³ (was 4.2 mm³)"]

      assert say.([change.("pin", "removed_mm3", 4.2, 0.05)]) ==
               ["pin now carves nothing (was 4.2 mm³)"]

      # A fit carve gains `already` without news, and a carve that left says nothing.
      assert say.([
               change.("stand_hole", "already", nil, false),
               change.("gone", "sealed", false, true)
             ]) ==
               []
    end

    test "says what changed in each add: loose or joined, the cuts it stops at, and what it adds" do
      block = %{"type" => "primitive", "shape" => "box", "size" => [12, 12, 12]}

      scene =
        scene([
          stand(),
          fixture("tape", %{"name" => "Tape", "parent" => "stand"}),
          hole(%{"id" => "block", "volume" => %{"kind" => "add"}, "source" => block})
        ])

      say = fn changed -> Volume.changes(scene, changed) end
      change = &%{"id" => "block", "field" => &1, "was" => &2, "now" => &3}

      assert say.([change.("added_mm3", 1699.2, 1342.9), change.("floats", false, true)]) == [
               "block now floats free of the Stand (was joined): it would print as a loose piece, and now adds 1342.9 mm³ (was 1699.2 mm³)"
             ]

      assert say.([change.("floats", true, false)]) == [
               "block now joins the Stand (was floating free)"
             ]

      assert say.([change.("trimmed_by", [], ["tape", "clay_holes()"])]) ==
               ["block now stops at the Tape's pocket and the Stand's screw holes"]

      assert say.([change.("trimmed_by", ["tape"], [])]) ==
               ["block no longer stops at the Tape's pocket"]

      # 1728 mm³ of block: 0.5 mm³ is nothing.
      assert say.([change.("added_mm3", 1699.2, 0.5)]) == [
               "block now adds nothing (was 1699.2 mm³)"
             ]

      # A carve made an add has no list to compare.
      assert say.([change.("trimmed_by", nil, ["tape"])]) == []
    end
  end

  describe "volumes are never parts" do
    test "the assembly check doesn't count them or see them", %{project: project} do
      scene = scene([stand(), hole(), hole(%{"id" => "stand_hole_2"})])
      refute Mechanics.applies?(scene)

      for o <- scene.objects do
        path = Assembly.stl_path(project, o.id)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "solid x\nendsolid x\n")
      end

      assert project |> Spec.bodies(scene) |> Enum.map(& &1.id) == ["stand"]
    end

    test "renaming a volume leaves the assembly check current; renaming its part doesn't", %{
      project: project
    } do
      scene = scene([stand(), hole()])
      hash = &Spec.input_hash(project, &1, %{}, [])

      renamed = fn id ->
        %{
          scene
          | objects: Enum.map(scene.objects, &if(&1.id == id, do: %{&1 | name: "New"}, else: &1))
        }
      end

      assert hash.(renamed.("stand_hole")) == hash.(scene)
      refute hash.(renamed.("stand")) == hash.(scene)
    end

    test "a look draws a volume only when it's highlighted, and never frames by it", %{
      project: project
    } do
      scene = scene([stand(), hole()])
      rendered = Map.new(~w(stand stand_hole), &{&1, %{stl: Assembly.stl_path(project, &1)}})

      alpha = fn opts ->
        {:ok, spec} = Look.spec(scene, %{}, rendered, opts)
        Map.new(spec["objects"], &{&1["id"], &1["alpha"]})
      end

      assert alpha.([]) == %{"stand" => 1.0, "stand_hole" => 0.0}
      assert alpha.(highlight: ["stand_hole"]) == %{"stand" => 1.0, "stand_hole" => 0.35}

      {:ok, spec} = Look.spec(scene, %{}, rendered, highlight: ["stand_hole"])
      assert Enum.all?(spec["views"], &(&1["fit"] == ["stand"]))
    end
  end

  describe "zones: slicer path, export spec, notes, and plugin derive" do
    @tag spec: "clay.print_export.volume_zones"
    test "Studio.path_for_slicer/1 opens a 3MF for one part when it carries a zone", %{
      project: project
    } do
      put!(project, [stand()])
      assert {:stl, _} = Studio.path_for_slicer(project)

      {:ok, _} =
        Scene.put_object(
          project,
          hole(%{
            "id" => "stand_stronger",
            "name" => "Stronger here",
            "volume" => %{"kind" => "settings", "settings" => %{"sparse_infill_density" => 100}}
          })
        )

      assert {:export, _} = Studio.path_for_slicer(project)
    end

    @tag spec: "clay.print_export.volume_zones"
    test "Export.Spec.part/4 serializes anchor-pinned zones with part-frame matrices and formatted settings",
         %{project: project} do
      sc =
        scene([
          stand(%{"transform" => %{"translate" => [50, 0, 0]}}),
          hole(%{
            "id" => "stand_stronger",
            "name" => "Stronger here",
            "anchor" => "hinge",
            "volume" => %{"kind" => "settings", "settings" => Volume.presets()["stronger"]},
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]},
            "transform" => %{"translate" => [0, 0, 2]}
          }),
          hole(%{
            "id" => "stand_sup",
            "name" => "Supports here",
            "volume" => %{"kind" => "supports"},
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [8, 8, 4]},
            "transform" => %{"translate" => [5, 0, 0]}
          }),
          hole(%{
            "id" => "stand_block_sup",
            "name" => "No supports here",
            "volume" => %{"kind" => "no_supports"},
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [6, 6, 4]},
            "transform" => %{"translate" => [-5, 0, 0]}
          })
        ])

      anchors = %{
        "stand" => %{
          "hinge" => [
            1.0,
            0.0,
            0.0,
            10.0,
            0.0,
            1.0,
            0.0,
            0.0,
            0.0,
            0.0,
            1.0,
            5.0,
            0.0,
            0.0,
            0.0,
            1.0
          ]
        }
      }

      part = Clay.Export.Spec.part(project, sc, anchors, Scene.get(sc, "stand"))

      assert [stronger, sup, blocker] = part["zones"]
      assert stronger["id"] == "stand_stronger"
      assert stronger["kind"] == "settings"
      assert stronger["volume_mm3"] == 1000.0

      # Part-frame matrix cancels stand's [50, 0, 0] world translation: hinge [10, 0, 5] + [0, 0, 2] = [10, 0, 7]
      assert Enum.at(stronger["matrix"], 3) == 10.0
      assert Enum.at(stronger["matrix"], 11) == 7.0
      assert stronger["settings"]["sparse_infill_density"] == "30%"
      assert stronger["settings"]["wall_loops"] == "6"

      assert sup["kind"] == "supports"
      refute Map.has_key?(sup, "settings")
      assert blocker["kind"] == "no_supports"
    end

    test "Volume.notes/2 warns when a zone doesn't reach its part" do
      sc =
        scene([
          stand(),
          hole(%{
            "id" => "stand_zone",
            "volume" => %{"kind" => "settings", "settings" => %{"sparse_infill_density" => 100}},
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
          })
        ])

      assert Volume.notes(sc, %{
               "stand" => %{"volumes" => %{"stand_zone" => %{"covers_mm3" => 0.0}}}
             }) ==
               %{"stand_zone" => ["Doesn't reach the Stand: it changes nothing."]}

      assert Volume.notes(sc, %{
               "stand" => %{"volumes" => %{"stand_zone" => %{"covers_mm3" => 250.0}}}
             }) ==
               %{}
    end

    test "Place.aside/3 moves geometry volumes to the source and keeps zone volumes on the derived part" do
      sc =
        scene([
          stand(),
          hole(),
          hole(%{
            "id" => "stand_zone",
            "volume" => %{"kind" => "settings", "settings" => %{"wall_loops" => 6}}
          })
        ])

      {derived_scene, src_id} = Clay.Plugins.Place.aside(sc, Scene.get(sc, "stand"), "Texture")
      assert Scene.get(derived_scene, "stand_hole").parent == src_id
      assert Scene.get(derived_scene, "stand_zone").parent == "stand"
    end
  end
end
