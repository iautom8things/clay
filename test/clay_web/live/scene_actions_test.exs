defmodule ClayWeb.SceneActionsTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui

  alias Clay.Scene
  alias Clay.Scene.{Math, Object}
  alias ClayWeb.SceneActions

  defp object(fields) do
    Object.from_map(
      Map.merge(
        %{
          "id" => "tape",
          "role" => "fixture",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [80, 40, 85]}
        },
        fields
      )
    )
  end

  defp traced_fixture(id, name, points),
    do:
      object(%{
        "id" => id,
        "name" => name,
        "source" => %{"type" => "outline", "points" => points}
      })

  describe "motion_preset/3" do
    @identity [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]

    test "clears the object's own extent plus 10 mm" do
      assert SceneActions.motion_preset("lift", @identity, [25, 25, 120]) == %{
               "motion" => %{"path" => [%{"translate" => [0, 0, 130]}]}
             }

      assert SceneActions.motion_preset("slide", @identity, [80, 40, 85]) == %{
               "motion" => %{"path" => [%{"translate" => [0, -50, 0]}]}
             }
    end

    test "goes up in the world when the object is turned, with the path in its own frame" do
      # Rotated 90 degrees about X: the object's +Y points up, so its 40 mm depth is its height.
      turned = [1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0, 0, 0, 0, 1]

      assert SceneActions.motion_preset("lift", turned, [25, 40, 120]) == %{
               "motion" => %{"path" => [%{"translate" => [0, 50, 0]}]}
             }
    end

    test "falls back to a fixed distance before the first render; unknown presets change nothing" do
      assert SceneActions.motion_preset("lift", @identity, nil) == %{
               "motion" => %{"path" => [%{"translate" => [0, 0, 60]}]}
             }

      assert SceneActions.motion_preset("clear", @identity, nil) == %{"motion" => nil}
      assert SceneActions.motion_preset("spin", @identity, [1, 1, 1]) == nil
    end
  end

  describe "change/2" do
    test "an axis input changes only that axis" do
      o = object(%{"transform" => %{"translate" => [1, 2, 3], "rotate" => [0, 0, 5]}})

      assert SceneActions.change(o, %{"_target" => ["ty"], "ty" => "-7.25"}) ==
               %{"transform" => %{"translate" => [1, -7.25, 3]}}

      assert SceneActions.change(o, %{"_target" => ["rx"], "rx" => "90"}) == %{
               "transform" => %{"rotate" => [90, 0, 5]}
             }
    end

    test "a half-typed or empty number is not a change yet" do
      o = object(%{})
      assert SceneActions.change(o, %{"_target" => ["tx"], "tx" => ""}) == nil
      assert SceneActions.change(o, %{"_target" => ["tx"], "tx" => "-"}) == nil
      assert SceneActions.change(o, %{"_target" => ["clearance"], "clearance" => "-1"}) == nil
    end

    test "a keyframe edit keeps the others, and a zero rotation is left out" do
      o =
        object(%{
          "motion" => %{"path" => [%{"translate" => [0, -60, 0]}, %{"translate" => [0, -60, 0]}]}
        })

      params = %{"_target" => ["m", "1", "tz"], "m" => %{"1" => %{"tz" => "40"}}}

      assert SceneActions.change(o, params) ==
               %{
                 "motion" => %{
                   "path" => [%{"translate" => [0, -60, 0]}, %{"translate" => [0, -60, 40]}]
                 }
               }
    end

    test "library params may be zero; primitive sizes must be positive" do
      lib =
        object(%{
          "source" => %{"type" => "library", "name" => "tape_measure", "params" => %{"clip" => 1}}
        })

      assert SceneActions.change(lib, %{"_target" => ["src", "clip"], "src" => %{"clip" => "0"}}) ==
               %{"source" => %{"params" => %{"clip" => 0}}}

      box = object(%{})
      assert SceneActions.change(box, %{"_target" => ["src", "y"], "src" => %{"y" => "0"}}) == nil

      assert SceneActions.change(box, %{"_target" => ["src", "y"], "src" => %{"y" => "42.5"}}) ==
               %{"source" => %{"size" => [80, 42.5, 85]}}
    end

    test "a role is a change only when the app offers it: never volume or source" do
      o = object(%{})

      assert SceneActions.change(o, %{"_target" => ["role"], "role" => "context"}) == %{
               "role" => "context"
             }

      assert SceneActions.change(o, %{"_target" => ["role"], "role" => "volume"}) == nil
      assert SceneActions.change(o, %{"_target" => ["role"], "role" => "source"}) == nil
    end
  end

  test "a new object takes the role the Add sheet asked for, or its default for volume and source" do
    add = &SceneActions.primitive_object([], %{"shape" => "box", "role" => &1})

    assert add.("part")["role"] == "part"
    assert add.("volume")["role"] == "part"
    assert add.("source")["role"] == "part"
  end

  test "a rotation stepped past 180 wraps into (-180, 180]" do
    o = object(%{"transform" => %{"rotate" => [0, 0, 180]}})

    assert SceneActions.change(o, %{"_target" => ["rz"], "rz" => "185"}) ==
             %{"transform" => %{"rotate" => [0, 0, -175]}}

    assert SceneActions.change(object(%{}), %{"_target" => ["tx"], "tx" => "-1"}) ==
             %{"transform" => %{"translate" => [-1, 0, 0]}}
  end

  test "removing the last step removes the motion" do
    o = object(%{"motion" => %{"path" => [%{"translate" => [0, 0, 60]}]}})
    assert SceneActions.remove_step(o, 0) == %{"motion" => nil}
  end

  test "unique_id slugs the name and skips taken ids" do
    objects = [object(%{"id" => "tape"}), object(%{"id" => "tape_2"})]
    assert SceneActions.unique_id(objects, "Tape!") == "tape_3"
    assert SceneActions.unique_id(objects, "25 ft Tape", &(&1 == "25_ft_tape")) == "25_ft_tape_2"
    assert SceneActions.unique_id([], "???") == "object"
  end

  test "view_note gives the camera as the azimuth and elevation look takes" do
    snapshot = %{
      "camera" => %{"position" => [100, -100, 0], "target" => [0, 0, 0]},
      "selected" => "tape",
      "t" => 0.5
    }

    note =
      SceneActions.view_note(".clay/media/view_1.png", snapshot, [object(%{"name" => "Tape"})])

    assert note =~ "azimuth 315°, elevation 0°, 141 mm from (0, 0, 0)"
    assert note =~ "t = 0.5"
    assert note =~ "selected: tape (Tape, fixture)"
  end

  test "view_note divides the distance by the camera's magnification" do
    note = fn camera ->
      SceneActions.view_note(
        "v.png",
        %{"camera" => Map.merge(%{"position" => [0, -300, 0], "target" => [0, 0, 0]}, camera)},
        []
      )
    end

    assert note.(%{"zoom" => 4}) =~ "elevation 0°, 75 mm from (0, 0, 0)"
    assert note.(%{"zoom" => 2.5}) =~ ", 120 mm from"
    assert note.(%{}) =~ ", 300 mm from"
    assert note.(%{"zoom" => 0}) =~ ", 300 mm from"
    assert note.(%{"zoom" => "x"}) =~ ", 300 mm from"
    assert note.(%{"zoom" => 1.0e-320}) =~ ", 300 mm from"
    assert note.(%{"zoom" => 1000}) =~ ", 1 mm from"
  end

  test "view_note says which side a section keeps and what was measured" do
    snapshot = %{
      "camera" => %{"position" => [100, -100, 0], "target" => [0, 0, 0]},
      "section" => %{"axis" => "y", "offset" => 0, "keep" => "above"},
      "measure" => %{"a" => [0, 0, 0], "b" => [3, 4, 0], "mm" => 5}
    }

    note = SceneActions.view_note(".clay/media/view_1.png", snapshot, [])
    assert note =~ "section y = 0.0 mm, keeping y >= 0.0 (keep: above)"
    assert note =~ "measured 5.0 mm between (0.0, 0.0, 0.0) and (3.0, 4.0, 0.0)"

    refute SceneActions.view_note(
             "v.png",
             %{"section" => %{"axis" => "w"}, "measure" => %{"mm" => "x"}},
             []
           ) =~ "section"
  end

  describe "world axes" do
    # Hung from an anchor turned upside down: the object's own +Z points down.
    @flipped Math.from_transform(%{"rotate" => [180, 0, 0]})

    test "frames/3 is the parent's pose with its anchor, and the object's own turn on top" do
      box = %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}

      scene =
        Scene.from_map(%{
          "objects" => [
            %{"id" => "base", "role" => "part", "source" => box},
            %{
              "id" => "square",
              "role" => "fixture",
              "source" => box,
              "parent" => "base",
              "anchor" => "hang",
              "transform" => %{"rotate" => [0, 0, 90]}
            },
            %{"id" => "loose", "role" => "fixture", "source" => box}
          ]
        })

      anchors = %{
        "base" => %{
          "hang" => Math.from_transform(%{"translate" => [20, -30, 55], "rotate" => [180, 0, 0]})
        }
      }

      frames = SceneActions.frames(scene, "square", anchors)

      assert Math.close?(frames.frame, @flipped)

      assert Math.close?(
               frames.world,
               Math.multiply(@flipped, Math.from_transform(%{"rotate" => [0, 0, 90]}))
             )

      assert SceneActions.frames(scene, "loose", anchors) == %{
               frame: Math.identity(),
               world: Math.identity()
             }

      assert SceneActions.frames(scene, nil, anchors) == %{
               frame: Math.identity(),
               world: Math.identity()
             }
    end

    test "stepping up moves up in the world under a flipped anchor; the fields show world numbers" do
      frames = %{frame: @flipped, world: @flipped}

      assert SceneActions.change(object(%{}), %{"_target" => ["tz"], "tz" => "1"}, frames) == %{
               "transform" => %{"translate" => [0, 0, -1]}
             }

      assert SceneActions.position(object(%{"transform" => %{"translate" => [2, 3, -1]}}), frames) ==
               [2, -3, 1]

      typed = %{"_target" => ["ty"], "ty" => "-8"}

      assert SceneActions.change(
               object(%{"transform" => %{"translate" => [2, 3, -1]}}),
               typed,
               frames
             ) == %{"transform" => %{"translate" => [2, 8, -1]}}
    end

    test "a motion step shows and edits its move along the world axes" do
      o = object(%{"motion" => %{"path" => [%{"translate" => [0, 0, -40]}]}})
      frames = %{frame: Math.identity(), world: @flipped}
      assert SceneActions.step_move(hd(SceneActions.keyframes(o)), frames) == [0, 0, 40]

      params = %{"_target" => ["m", "0", "tz"], "m" => %{"0" => %{"tz" => "60"}}}

      assert SceneActions.change(o, params, frames) == %{
               "motion" => %{"path" => [%{"translate" => [0, 0, -60]}]}
             }
    end
  end

  describe "trace picks" do
    test "every traced object starts picked, named after its id, 10 mm thick" do
      assert SceneActions.default_picks([%{"id" => "t1"}, %{"id" => "t12"}]) == %{
               "t1" => %{"on" => true, "name" => "Tool 1", "thickness" => 10},
               "t12" => %{"on" => true, "name" => "Tool 12", "thickness" => 10}
             }
    end

    # Tracing.add_objects rounds the traced points to the micron.
    @traced [
      %{"id" => "t1", "points" => [[-10.00049, -5.0], [10.0, -5.0001], [0.0, 8.66]]},
      %{"id" => "t2", "points" => [[0.0, 0.0], [30.0, 0.0], [30.0, 4.0], [0.0, 4.0]]}
    ]

    test "a traced outline already in the scene is found by its points, whoever added it" do
      objects = [
        object(%{}),
        traced_fixture("chisel", "Chisel", [[-10.0, -5.0], [10.0, -5.0], [0.0, 8.66]]),
        # Another trace's outline, one point off by a millimetre.
        traced_fixture("ruler", "Ruler", [[0.0, 0.0], [30.0, 0.0], [30.0, 5.0], [0.0, 4.0]])
      ]

      in_scene = SceneActions.traced_in_scene(@traced, objects)
      assert in_scene == %{"t1" => "Chisel"}

      assert %{"t1" => %{"on" => false}, "t2" => %{"on" => true}} =
               SceneActions.default_picks(@traced, in_scene)
    end

    test "adding picks only the rows switched on that aren't in the scene yet" do
      picks = %{
        "t1" => %{"on" => true, "name" => "Chisel", "thickness" => 22},
        "t2" => %{"on" => true, "name" => "Ruler", "thickness" => 2}
      }

      assert SceneActions.trace_chosen(@traced, picks, %{"t1" => "Chisel"}) == [
               %{"id" => "t2", "name" => "Ruler", "thickness" => 2}
             ]

      assert SceneActions.trace_chosen(@traced, put_in(picks, ["t2", "on"], false), %{}) == [
               %{"id" => "t1", "name" => "Chisel", "thickness" => 22}
             ]
    end

    test "a form change updates the rows it sends; a thickness counts once it's a number above 0" do
      picks = SceneActions.default_picks([%{"id" => "t1"}, %{"id" => "t2"}])

      picks =
        SceneActions.merge_picks(picks, %{
          "t1" => %{"on" => "false", "name" => " Chisel ", "thickness" => "22.5"}
        })

      assert picks["t1"] == %{"on" => false, "name" => "Chisel", "thickness" => 22.5}
      assert picks["t2"] == %{"on" => true, "name" => "Tool 2", "thickness" => 10}

      for typed <- ["", "-", "0", "abc"] do
        assert SceneActions.merge_picks(picks, %{"t1" => %{"thickness" => typed}})["t1"][
                 "thickness"
               ] == 22.5
      end
    end
  end

  test "store_snapshot only accepts PNG data" do
    project = %Clay.Project{slug: "x", dir: System.tmp_dir!()}

    assert SceneActions.store_snapshot(
             project,
             "data:image/png;base64," <> Base.encode64("not a png")
           ) == :error

    assert SceneActions.store_snapshot(project, "data:image/jpeg;base64,AAAA") == :error
  end

  @tag :tmp_dir
  @tag spec: "clay.history.restore_and_undo"
  test "new part publishes its source and scene together and cleans up a refused source", %{
    tmp_dir: dir
  } do
    project = %Clay.Project{slug: "new_part", dir: dir}
    File.mkdir_p!(Clay.Project.clay_dir(project))

    assert {:ok, part} = SceneActions.new_part(project, [], %{"name" => "Bracket"})
    assert part.id == "bracket"
    assert File.read!(Path.join(dir, part.source["file"])) =~ "module body()"
    assert Scene.get(Scene.load(project), part.id).source == part.source

    assert {:error, ~s(rejected: parent "missing" doesn't exist)} =
             SceneActions.new_part(project, [], %{"name" => "Rejected", "parent" => "missing"})

    refute File.exists?(Path.join(dir, "rejected.scad"))
    refute Scene.get(Scene.load(project), "rejected")
    assert Scene.get(Scene.load(project), part.id).source == part.source
  end

  describe "direct CAD quick actions" do
    test "drop_to_bed seats a floating or rotated object flush on Z = 0 and no-ops when already grounded" do
      scene = %Scene{
        objects: [
          %Object{
            id: "box",
            name: "Box",
            role: "part",
            source: %{"type" => "primitive", "shape" => "box", "size" => [40, 20, 10]},
            transform: %{"translate" => [15, -8, 12.5], "rotate" => [0, 0, 0]}
          },
          %Object{
            id: "grounded",
            name: "Grounded",
            role: "part",
            source: %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 10]},
            transform: %{"translate" => [5, 5, 0], "rotate" => [0, 0, 0]}
          },
          %Object{
            id: "tilted",
            name: "Tilted",
            role: "part",
            source: %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 10]},
            transform: %{"translate" => [0, 0, 0], "rotate" => [90, 0, 0]}
          }
        ]
      }

      assert {:ok, %{"transform" => %{"translate" => [15, -8, 0]}}} =
               SceneActions.drop_to_bed(scene, "box", %{}, nil)

      assert :noop == SceneActions.drop_to_bed(scene, "grounded", %{}, nil)

      # A 20x20x10 box rotated 90° around X spans Z in [-10, 10], so dropping raises tz by +10.
      assert {:ok, %{"transform" => %{"translate" => [0, 0, 10]}}} =
               SceneActions.drop_to_bed(scene, "tilted", %{}, nil)
    end

    test "center_on_bed moves X/Y center to 0,0 while keeping lowest Z flush on 0" do
      scene = %Scene{
        objects: [
          %Object{
            id: "sphere",
            name: "Sphere",
            role: "part",
            source: %{"type" => "primitive", "shape" => "sphere", "d" => 30},
            transform: %{"translate" => [25, -18, 40], "rotate" => [0, 0, 0]}
          }
        ]
      }

      # Sphere radius is 15 centered at origin, so sitting flush on Z=0 means tz = 15.
      assert {:ok, %{"transform" => %{"translate" => [0, 0, 15]}}} =
               SceneActions.center_on_bed(scene, "sphere", %{}, nil)
    end

    test "can_flatten_bottom? is true only for non-laser mesh objects" do
      mesh_part = %Object{
        id: "scan",
        role: "part",
        source: %{"type" => "mesh", "file" => "s.stl"}
      }

      scad_part = %Object{
        id: "box",
        role: "part",
        source: %{"type" => "scad", "file" => "b.scad"}
      }

      vol = %Object{id: "v", role: "volume", source: %{"type" => "mesh", "file" => "s.stl"}}

      assert SceneActions.can_flatten_bottom?(mesh_part)
      refute SceneActions.can_flatten_bottom?(scad_part)
      refute SceneActions.can_flatten_bottom?(vol)
    end
  end
end
