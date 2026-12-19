defmodule Clay.SceneTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  import ExUnit.CaptureLog

  alias Clay.Project
  alias Clay.Scene
  alias Clay.Scene.Math
  alias Clay.Scene.Object

  # Other agents run these tests concurrently in the same checkout, and ExUnit's
  # :tmp_dir is the same path in every run, so each test makes its own.
  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-scene-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    %{tmp_dir: dir}
  end

  defp close?(a, b, tol \\ 1.0e-6), do: Math.close?(a, b, tol)
  defp origin(m), do: Math.transform_point(m, [0, 0, 0])

  defp scene(objects), do: Scene.from_map(%{"objects" => objects})

  defp obj(id, role, extra \\ %{}) do
    source =
      case role do
        "part" -> %{"type" => "scad", "file" => "#{id}.scad"}
        _ -> %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      end

    Map.merge(%{"id" => id, "role" => role, "source" => source}, extra)
  end

  defp project(dir, opts \\ []) do
    File.write!(Path.join(dir, "holder.scad"), "cube(10);\n")
    File.mkdir_p!(Path.join(dir, ".clay"))

    if opts[:reference],
      do: File.write!(Path.join(dir, ".clay/reference.stl"), "solid x\nendsolid x\n")

    if scene = opts[:scene],
      do: File.write!(Path.join(dir, ".clay/scene.json"), Jason.encode!(scene))

    %Project{slug: "zt_scene_test", dir: dir, title: "Holder", main: "holder.scad"}
  end

  defp file_scene(project), do: project |> Scene.path() |> File.read!() |> Jason.decode!()

  # holder on a wall, rotated; tape pinned into the holder's pocket anchor and lifting out.
  @anchors %{"holder" => %{"pocket" => Math.from_transform(%{"translate" => [0, 0, 2.4]})}}
  defp holder_scene(holder_transform \\ %{"translate" => [100, 0, 0], "rotate" => [0, 0, 90]}) do
    scene([
      obj("holder", "part", %{"transform" => holder_transform}),
      obj("tape", "fixture", %{
        "parent" => "holder",
        "anchor" => "pocket",
        "transform" => %{"translate" => [1, 2, 3]},
        "motion" => %{"path" => [%{"translate" => [0, 0, 90]}]}
      })
    ])
  end

  describe "validate/1" do
    test "accepts the scene from docs/SCENES.md" do
      doc = %{
        "version" => 1,
        "objects" => [
          %{
            "id" => "holder",
            "name" => "Tape measure holder",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "holder.scad", "defines" => %{}},
            "parent" => nil,
            "anchor" => nil,
            "transform" => %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]},
            "color" => "#f59e0b",
            "visible" => true
          },
          %{
            "id" => "tape",
            "name" => "25 ft tape measure",
            "role" => "fixture",
            "source" => %{
              "type" => "library",
              "name" => "tape_measure",
              "params" => %{"width" => 80}
            },
            "parent" => "holder",
            "anchor" => "pocket",
            "clearance" => 0.5,
            "motion" => %{"path" => [%{"translate" => [0, 0, 90]}]},
            "color" => "#60a5fa",
            "visible" => true
          },
          obj("wall", "context", %{"source" => %{"type" => "mesh", "file" => "scans/wall.STL"}}),
          obj("drill", "fixture", %{
            "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 40, "h" => 200}
          })
        ]
      }

      assert :ok = doc |> Scene.from_map() |> Scene.validate()
    end

    @tag spec: ["clay.scene.validation_errors"]
    test "reports every problem at once" do
      bad =
        scene([
          obj("a", "part"),
          obj("a", "part"),
          obj("Bad-Id", "part"),
          obj("tape\n", "part"),
          obj("b", "gadget"),
          obj("c", "fixture", %{"parent" => "ghost"}),
          obj("d", "fixture", %{"anchor" => "pocket"}),
          obj("e", "part", %{"source" => %{"type" => "scad", "file" => "../other/x.scad"}}),
          obj("f", "part", %{"source" => %{"type" => "scad", "file" => "x.scad", "define" => %{}}}),
          obj("g", "fixture", %{
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [1, 0, 1]}
          }),
          obj("h", "fixture", %{"source" => %{"type" => "blob"}}),
          obj("i", "fixture", %{"transform" => %{"rotation" => [0, 0, 1]}}),
          obj("j", "fixture", %{"motion" => %{"path" => []}}),
          obj("k", "fixture", %{"motion" => %{"path" => [%{"translate" => [0, 0]}]}}),
          obj("l", "fixture", %{"clearance" => -1, "color" => "blue", "visible" => "yes"}),
          obj("m", "fixture", %{"source" => %{"type" => "mesh", "file" => "/etc/passwd.stl"}}),
          obj("n", "fixture", %{"source" => %{"type" => "outline", "points" => [[0, 0], [1, 0]]}}),
          obj("o", "fixture", %{
            "source" => %{
              "type" => "outline",
              "points" => [[0, 0], [9, 0], [0, 9]],
              "holes" => [[[1, 1], [2, 1], [1]]],
              "thickness" => 0
            }
          }),
          obj("p", "fixture", %{
            "source" => %{
              "type" => "outline",
              "points" => [[0, 0], [9, 0], [0, 9]],
              "camera" => %{"height" => 0, "nadir" => [1, 2]},
              "sides" => "square"
            }
          })
        ])

      assert {:error, msg} = Scene.validate(bad)

      for expected <- [
            ~s(duplicate id "a"),
            "Bad-Id: id must match",
            "tape\n: id must match",
            "b: role must be one of",
            ~s(c: parent "ghost" doesn't exist),
            ~s(d: anchor "pocket" needs a parent),
            "e: source.file must be inside the project",
            "f: source scad doesn't take define",
            "g: box needs size",
            ~s(h: source type "blob"),
            "i: transform doesn't take rotation",
            "j: motion must be",
            "k: motion.path[1].translate must be 3 numbers",
            "l: clearance must be a number >= 0",
            "l: color must be #rrggbb",
            "l: visible must be true or false",
            "m: source.file must be inside the project",
            "n: outline needs points [[x, y], ...], at least 3",
            "o: outline holes must each be at least 3 [x, y] points",
            "o: outline thickness must be a number > 0",
            ~s(p: outline camera must be {"height": mm > 0, "nadir": [x, y]}),
            "p: outline sides must be straight, round or uneven"
          ] do
        assert msg =~ expected
      end
    end

    test "accepts a traced outline, with or without holes and thickness" do
      outline = fn extra ->
        obj("tool", "fixture", %{
          "source" =>
            Map.merge(%{"type" => "outline", "points" => [[0, 0], [30, 0], [0, 20.5]]}, extra)
        })
      end

      assert :ok = Scene.validate(scene([outline.(%{})]))

      assert :ok =
               Scene.validate(
                 scene([outline.(%{"holes" => [[[1, 1], [2, 1], [1, 2]]], "thickness" => 18})])
               )

      assert {:error, msg} = Scene.validate(scene([outline.(%{"size" => [1, 1, 1]})]))
      assert msg =~ "source outline doesn't take size"
    end

    test "accepts a traced outline's camera with each sides its parallax correction knows" do
      camera = %{"height" => 481.9, "nadir" => [-39.57, 29.34]}

      for sides <- ["straight", "round", "uneven"] do
        source = %{
          "type" => "outline",
          "points" => [[0, 0], [30, 0], [0, 20.5]],
          "thickness" => 22,
          "camera" => camera,
          "sides" => sides
        }

        assert :ok = Scene.validate(scene([obj("tool", "fixture", %{"source" => source})]))
        assert {_near, _far, _nadir} = Clay.Tracing.parallax_scale(source)
      end
    end

    @tag spec: ["clay.scene.validation_errors"]
    test "rejects parent cycles" do
      looped =
        scene([
          obj("a", "part", %{"parent" => "c"}),
          obj("b", "part", %{"parent" => "a"}),
          obj("c", "part", %{"parent" => "b"})
        ])

      assert {:error, msg} = Scene.validate(looped)
      assert msg =~ "a: parent chain loops back to itself"

      assert {:error, "a: can't be its own parent"} =
               Scene.validate(scene([obj("a", "part", %{"parent" => "a"})]))
    end
  end

  describe "world matrices" do
    @tag spec: ["clay.scene.world_transform_chain"]
    test "chain the parent, the anchor, then the object's own transform" do
      s = holder_scene()

      # tape origin: [1, 2, 3] + pocket [0, 0, 2.4], turned 90° about Z, then moved to x = 100.
      assert close?(origin(Scene.world_matrix(s, "tape", @anchors)), [98, 1, 5.4])
      assert close?(origin(Scene.world_matrix(s, "holder", @anchors)), [100, 0, 0])
    end

    @tag spec: ["clay.scene.world_transform_chain"]
    test "sub-objects follow every ancestor" do
      s =
        scene([
          obj("wall", "context", %{
            "transform" => %{"translate" => [0, 500, 0], "rotate" => [0, 0, 180]}
          }),
          obj("rail", "context", %{
            "parent" => "wall",
            "transform" => %{"translate" => [0, 0, 1000]}
          }),
          obj("holder", "part", %{
            "parent" => "rail",
            "anchor" => "lip",
            "transform" => %{"translate" => [50, 0, 0]}
          })
        ])

      anchors = %{
        "rail" => %{
          "lip" => Math.from_transform(%{"translate" => [0, 10, 0], "rotate" => [0, 0, 90]})
        }
      }

      # [50, 0, 0] in the lip frame is [0, 60, 0] on the rail, which the wall turns to [0, -60, 1000].
      assert close?(origin(Scene.world_matrix(s, "holder", anchors)), [0, 440, 1000])
    end

    @tag spec: ["clay.scene.world_transform_chain"]
    test "an anchor the parent doesn't publish counts as the identity and is reported" do
      s = holder_scene()
      assert close?(origin(Scene.world_matrix(s, "tape", %{})), [98, 1, 3])
      assert Scene.missing_anchors(s, %{}) == [{"tape", "holder", "pocket"}]
      assert Scene.missing_anchors(s, @anchors) == []
    end

    @tag spec: ["clay.scene.motion_frames"]
    test "motion runs through its keyframes at t = i/n, in the object's own frame" do
      s =
        scene([
          obj("ruler", "fixture", %{
            "transform" => %{"rotate" => [0, 0, 90]},
            "motion" => %{
              "path" => [
                %{"translate" => [-60, 0, 0]},
                %{"translate" => [-60, 0, 40], "rotate" => [0, 0, 90]}
              ]
            }
          })
        ])

      at = fn t -> Scene.world_matrix(s, "ruler", %{}, t) end

      # The object is turned 90° about Z, so its own -X is world -Y.
      assert close?(origin(at.(0.0)), [0, 0, 0])
      assert close?(origin(at.(0.25)), [0, -30, 0])
      assert close?(origin(at.(0.5)), [0, -60, 0])
      assert close?(origin(at.(0.75)), [0, -60, 20])
      assert close?(origin(at.(1.0)), [0, -60, 40])

      # Rotation interpolates too: 45° into the second segment's 90° turn at t = 0.75.
      assert close?(
               at.(0.75),
               Math.from_transform(%{"translate" => [0, -60, 20], "rotate" => [0, 0, 135]})
             )

      assert at.(0.0) == Scene.world_matrix(s, "ruler", %{})
      assert close?(at.(1.7), at.(1.0))
    end

    @tag spec: ["clay.scene.motion_frames"]
    test "children follow their parent's motion" do
      s =
        scene([
          obj("drawer", "fixture", %{"motion" => %{"path" => [%{"translate" => [0, -100, 0]}]}}),
          obj("tray", "fixture", %{
            "parent" => "drawer",
            "transform" => %{"translate" => [0, 0, 5]}
          }),
          obj("shelf", "part")
        ])

      assert Scene.moving?(s, "drawer")
      assert Scene.moving?(s, "tray")
      refute Scene.moving?(s, "shelf")

      frames = Scene.world_frames(s, "tray", %{}, 4)
      assert length(frames) == 5

      for {frame, y} <- Enum.zip(frames, [0, -25, -50, -75, -100]) do
        assert close?(origin(frame), [0, y, 5])
      end
    end

    test "relative_frames put the fixture in the part's frame, independent of where the part is" do
      poses =
        for holder_t <- [
              %{},
              %{"translate" => [100, 0, 0], "rotate" => [0, 0, 90]},
              %{"translate" => [-3, 7, 250], "rotate" => [90, 0, 30]}
            ] do
          Scene.relative_frames(holder_scene(holder_t), "tape", "holder", @anchors, 2)
        end

      for frames <- poses do
        assert [f0, f_half, f1] = frames
        assert close?(origin(f0), [1, 2, 5.4])
        assert close?(origin(f_half), [1, 2, 50.4])
        assert close?(origin(f1), [1, 2, 95.4])
      end
    end

    test "relative_frames move both objects at the same t" do
      s =
        scene([
          obj("drawer", "part", %{"motion" => %{"path" => [%{"translate" => [0, -60, 0]}]}}),
          obj("tool", "fixture", %{
            "parent" => "drawer",
            "transform" => %{"translate" => [0, 5, 2]}
          }),
          obj("wall", "context", %{"transform" => %{"translate" => [0, 0, 20]}})
        ])

      # A fixture riding the drawer stays in its slot, so its negative is a plain pocket.
      riding = Scene.relative_frames(s, "tool", "drawer", %{}, 2)
      assert Enum.all?(riding, &close?(origin(&1), [0, 5, 2]))

      # Seen from the drawer as it slides out, a still object moves the other way.
      still = s |> Scene.relative_frames("wall", "drawer", %{}, 2) |> Enum.map(&origin/1)
      assert close?(List.first(still), [0, 0, 20])
      assert close?(List.last(still), [0, 60, 20])
    end

    test "relative_frames sample every keyframe, so a sweep can't cut a path's corners" do
      # Five keyframes land at t = 0.2, 0.4, ...; none of them is a multiple of 1/24.
      path = for x <- [10, 20, 30, 40, 50], do: %{"translate" => [x, 0, rem(x, 20)]}
      s = scene([obj("holder", "part"), obj("tape", "fixture", %{"motion" => %{"path" => path}})])

      origins = s |> Scene.relative_frames("tape", "holder", %{}, 24) |> Enum.map(&origin/1)

      for %{"translate" => corner} <- path do
        assert Enum.any?(origins, &close?(&1, corner)), "no sample at #{inspect(corner)}"
      end

      assert hd(origins) == [0.0, 0.0, 0.0]
      assert close?(List.last(origins), [50, 0, 10])
    end

    test "a mate keeps the object's own anchor on the parent's while a slider moves it" do
      rail_seat = Math.from_transform(%{"translate" => [0, -9.5, 70], "rotate" => [0, 0, 0]})

      s =
        scene([
          obj("rail", "context", %{"transform" => %{"translate" => [0, 0, 500]}}),
          obj("board", "part", %{"parent" => "rail", "anchor" => "seat", "at" => "seat"}),
          obj("chisel", "fixture", %{
            "parent" => "board",
            "transform" => %{"translate" => [5, 0, 0]}
          })
        ])

      seat_world = Math.multiply(Scene.world_matrix(s, "rail", %{}), rail_seat)

      # A shadow board's seat is turned to hang it; a slider (the board growing) moves it.
      for own_seat <- [
            %{"translate" => [0, 45, -19.5], "rotate" => [-90, 0, 0]},
            %{"translate" => [0, 60, -19.5], "rotate" => [-90, 0, 0]}
          ] do
        anchors = %{
          "rail" => %{"seat" => rail_seat},
          "board" => %{"seat" => Math.from_transform(own_seat)}
        }

        board = Scene.world_matrix(s, "board", anchors)

        assert close?(Math.multiply(board, anchors["board"]["seat"]), seat_world)
        # What's pinned to the board rides along in the board's own frame.
        assert close?(
                 Scene.world_matrix(s, "chisel", anchors),
                 Math.multiply(board, Math.from_transform(%{"translate" => [5, 0, 0]}))
               )
      end

      assert Scene.missing_mates(s, %{"board" => %{}}) == [{"board", "seat"}]
      assert Scene.missing_mates(s, %{"board" => %{"seat" => rail_seat}}) == []
    end

    test "local_from_world inverts a mated chain" do
      anchors = %{
        "rail" => %{"seat" => Math.from_transform(%{"translate" => [0, 0, 70]})},
        "holder" => %{
          "seat" => Math.from_transform(%{"translate" => [3, 0, 45], "rotate" => [0, 0, 30]})
        }
      }

      s =
        scene([
          obj("rail", "context"),
          obj("holder", "part", %{"parent" => "rail", "anchor" => "seat", "at" => "seat"})
        ])

      target = Math.from_transform(%{"translate" => [10, -20, 130], "rotate" => [0, 0, 90]})
      local = Scene.local_from_world(s, "holder", target, anchors)

      moved = %{
        s
        | objects:
            Enum.map(s.objects, &if(&1.id == "holder", do: %{&1 | transform: local}, else: &1))
      }

      assert close?(Scene.world_matrix(moved, "holder", anchors), target)
    end

    test "local_from_world inverts the chain" do
      s = holder_scene()
      world = Scene.world_matrix(s, "tape", @anchors)

      assert close?(
               Math.from_transform(Scene.local_from_world(s, "tape", world, @anchors)),
               Math.from_transform(Scene.get(s, "tape").transform)
             )

      target = Math.from_transform(%{"translate" => [10, 20, 30], "rotate" => [0, 45, 0]})
      local = Scene.local_from_world(s, "tape", target, @anchors)

      moved = %{
        s
        | objects:
            Enum.map(s.objects, &if(&1.id == "tape", do: %{&1 | transform: local}, else: &1))
      }

      assert close?(Scene.world_matrix(moved, "tape", @anchors), target)
    end
  end

  describe "the implicit scene" do
    @tag spec: ["clay.scene.implicit_main"]
    test "is the main .scad as a part, plus the reference scan when there is one", %{tmp_dir: dir} do
      assert %Scene{objects: [main], error: nil} = Scene.load(project(dir))

      assert %Object{
               id: "main",
               role: "part",
               name: "Holder",
               implicit?: true,
               color: "#f59e0b",
               visible: true
             } = main

      assert main.source == %{"type" => "scad", "file" => "holder.scad", "defines" => %{}}

      assert %Scene{objects: [%Object{id: "main"}, ref]} =
               Scene.load(project(dir, reference: true))

      assert %Object{id: "reference", role: "reference", implicit?: true} = ref
      assert ref.source == %{"type" => "mesh", "file" => ".clay/reference.stl"}
    end

    @tag spec: ["clay.scene.implicit_main"]
    test "the first change persists main as a real object but never the reference", %{
      tmp_dir: dir
    } do
      p = project(dir, reference: true)

      assert {:ok, %Object{id: "tape", clearance: 0.4, color: "#60a5fa", visible: true}} =
               Scene.put_object(p, obj("tape", "fixture", %{"parent" => "main"}))

      assert %{"version" => 1, "objects" => [%{"id" => "main"} = main, %{"id" => "tape"}]} =
               file_scene(p)

      refute Map.has_key?(main, "implicit")

      assert [
               %Object{id: "main", implicit?: false},
               %Object{id: "tape"},
               %Object{id: "reference", implicit?: true}
             ] =
               Scene.load(p).objects
    end

    test "a reference that something is pinned to is written", %{tmp_dir: dir} do
      p = project(dir, reference: true)
      assert {:ok, _} = Scene.put_object(p, obj("clip", "part", %{"parent" => "reference"}))
      assert ["main", "reference", "clip"] = Enum.map(file_scene(p)["objects"], & &1["id"])
    end

    test "editing the implicit reference makes it real; removing it is refused", %{tmp_dir: dir} do
      p = project(dir, reference: true)
      assert {:error, msg} = Scene.remove_object(p, "reference")
      assert msg =~ "visible: false"

      assert {:ok, %Object{visible: false, implicit?: false}} =
               Scene.update_object(p, "reference", %{visible: false})

      assert %{"id" => "reference", "visible" => false} = List.last(file_scene(p)["objects"])
    end

    test "a project without a main .scad has an empty implicit scene", %{tmp_dir: dir} do
      assert %Scene{objects: []} = Scene.load(%{project(dir) | main: nil})
    end
  end

  describe "saving and editing" do
    test "a joint saved before a rule tightened still loads, saves unchanged and can be removed",
         %{tmp_dir: dir} do
      pins = %{"type" => "snap", "flex" => %{"body" => "pin"}, "purpose" => "Clicks."}

      joints = [
        Map.merge(pins, %{"id" => "pin_in_a", "a" => "pin", "b" => "a"}),
        # The flex body is a third part: the connector rule refuses it today.
        Map.merge(pins, %{"id" => "halves", "a" => "b", "b" => "a"})
      ]

      p =
        project(dir,
          scene: %{
            "version" => 1,
            "objects" => [obj("a", "part"), obj("b", "part"), obj("pin", "part")],
            "joints" => joints
          }
        )

      scene = Scene.load(p)
      assert scene.error == nil
      assert [{"halves", msg}] = Scene.broken(scene)
      assert msg =~ "halves: flex body pin is neither a nor b"

      # An unrelated edit saves, keeping the broken joint as it was.
      assert {:ok, _} = Scene.change_joints(p, &{:ok, &1})
      assert length(file_scene(p)["joints"]) == 2

      # Changing it to something still broken is refused; removing it works.
      assert {:error,
              "halves: a and b must be different objects; halves: flex body pin is neither a nor b. A connector that clicks into two parts needs a snap joint to each: pin into a (a: pin, b: a) and a onto pin (a: a, b: pin), both with flex body pin."} =
               Scene.change_joints(p, fn js ->
                 {:ok,
                  Enum.map(js, &if(&1["id"] == "halves", do: Map.put(&1, "a", "a"), else: &1))}
               end)

      assert {:ok, _} =
               Scene.change_joints(p, &{:ok, Enum.reject(&1, fn j -> j["id"] == "halves" end)})

      assert Scene.broken(Scene.load(p)) == []
    end

    test "save writes pretty JSON with id first, and load reads back the same scene", %{
      tmp_dir: dir
    } do
      p = project(dir)
      s = holder_scene()
      assert :ok = Scene.save(p, s)

      json = File.read!(Scene.path(p))

      assert json =~
               ~s(\n    {\n      "id": "holder",\n      "name": "holder",\n      "role": "part",)

      assert json =~
               ~s("source": {\n        "type": "scad",\n        "file": "holder.scad"\n      })

      assert json =~ ~s("translate": [100, 0, 0],\n        "rotate": [0, 0, 90])
      refute json =~ ~s("motion": null)

      assert json =~
               ~s("path": [\n          {\n            "translate": [0, 0, 90]\n          }\n        ])

      assert Scene.load(p) == s
      assert Scene.from_map(Scene.to_map(s)) == s
    end

    test "each new part takes a colour no other part has, unless one is given", %{tmp_dir: dir} do
      p = project(dir)

      assert {:ok,
              [%Object{color: "#10b981"}, %Object{color: "#123456"}, %Object{color: "#ec4899"}]} =
               Scene.add_objects(p, [
                 obj("a", "part"),
                 obj("b", "part", %{"color" => "#123456"}),
                 obj("c", "part")
               ])

      assert {:ok, %Object{color: "#f97316"}} = Scene.put_object(p, obj("d", "part"))
      assert {:ok, %Object{color: "#60a5fa"}} = Scene.put_object(p, obj("e", "fixture"))
    end

    test "add_objects adds all or nothing, and never replaces an object", %{tmp_dir: dir} do
      p = project(dir)

      assert {:ok, [%Object{id: "a", clearance: 0.4}, %Object{id: "b"}]} =
               Scene.add_objects(p, [obj("a", "fixture"), obj("b", "fixture", %{"parent" => "a"})])

      assert ["main", "a", "b"] = Enum.map(file_scene(p)["objects"], & &1["id"])
      before = File.read!(Scene.path(p))

      assert {:error, "already in the scene: a"} =
               Scene.add_objects(p, [obj("c", "fixture"), obj("a", "part")])

      assert {:error, msg} = Scene.add_objects(p, [obj("d", "fixture", %{"parent" => "nope"})])
      assert msg =~ ~s(parent "nope" doesn't exist)

      assert {:error, msg} = Scene.add_objects(p, [obj("e", "fixture", %{"clearence" => 1})])
      assert msg =~ "e: unknown fields: clearence"
      assert File.read!(Scene.path(p)) == before
    end

    test "replace_file puts back a saved file as it was, or removes it", %{tmp_dir: dir} do
      p = project(dir, scene: %{"version" => 1, "objects" => [obj("a", "part")]})
      broken = ~s({"version": 1, "objects": [{"id": "a", "clearence": 1}]}\n)

      assert :ok = Scene.replace_file(p, broken)
      assert File.read!(Scene.path(p)) == broken

      assert {:error,
              ".clay/scene.json: a: unknown fields: clearence (known: id, name, role, volume, source, parent, anchor, at, transform, clearance, motion, color, visible, holes, tolerance, print, laser, derived, cut_connection)"} =
               Scene.read(p)

      assert :ok = Scene.replace_file(p, nil)
      refute File.exists?(Scene.path(p))
      assert :ok = Scene.replace_file(p, nil)
      assert %Scene{objects: [%Object{id: "main", implicit?: true}]} = Scene.load(p)
    end

    test "save refuses an invalid scene and leaves the file alone", %{tmp_dir: dir} do
      p = project(dir, scene: %{"version" => 1, "objects" => []})
      assert {:error, msg} = Scene.save(p, scene([obj("x", "part", %{"parent" => "nope"})]))
      assert msg =~ ~s(parent "nope")
      assert file_scene(p) == %{"version" => 1, "objects" => []}
    end

    test "update_object merges transform and source shallowly and re-colours on a role change", %{
      tmp_dir: dir
    } do
      p = project(dir)

      {:ok, _} =
        Scene.put_object(
          p,
          obj("block", "part", %{
            "transform" => %{"translate" => [1, 2, 3], "rotate" => [0, 0, 45]}
          })
        )

      assert {:ok, o} =
               Scene.update_object(p, "block", %{"transform" => %{"translate" => [5, 5, 5]}})

      assert o.transform == %{"translate" => [5, 5, 5], "rotate" => [0, 0, 45]}

      assert {:ok, o} =
               Scene.update_object(p, "block", %{"source" => %{"defines" => %{"w" => 3}}})

      assert o.source == %{"type" => "scad", "file" => "block.scad", "defines" => %{"w" => 3}}

      assert {:ok, o} =
               Scene.update_object(p, "block", %{
                 "source" => %{"type" => "primitive", "shape" => "sphere", "d" => 8}
               })

      assert o.source == %{"type" => "primitive", "shape" => "sphere", "d" => 8}

      assert {:ok, %Object{role: "fixture", color: "#60a5fa", clearance: 0.4}} =
               Scene.update_object(p, "block", %{"role" => "fixture"})

      assert {:ok, %Object{role: "part", color: "#f59e0b", clearance: nil}} =
               Scene.update_object(p, "block", %{"role" => "part"})

      assert {:ok, %Object{clearance: 1.5}} =
               Scene.update_object(p, "block", %{"role" => "fixture", "clearance" => 1.5})

      assert {:ok, %Object{color: "#ff0000"}} =
               Scene.update_object(p, "block", %{"color" => "#ff0000", "role" => "context"})

      assert {:ok, %Object{motion: %{"path" => [_]}}} =
               Scene.update_object(p, "block", %{
                 "motion" => %{"path" => [%{"translate" => [0, 0, 9]}]}
               })

      assert {:ok, %Object{motion: nil}} = Scene.update_object(p, "block", %{"motion" => nil})

      assert %Object{transform: %{"translate" => [5, 5, 5]}, color: "#ff0000", role: "context"} =
               Scene.get(Scene.load(p), "block")
    end

    test "changes are validated before anything is written", %{tmp_dir: dir} do
      p = project(dir)
      {:ok, _} = Scene.put_object(p, obj("block", "part"))
      before = File.read!(Scene.path(p))

      assert {:error, "unknown fields: size" <> _} =
               Scene.update_object(p, "block", %{"size" => 3})

      assert {:error, "an object's id can't change"} =
               Scene.update_object(p, "block", %{"id" => "other"})

      assert {:error, ~s(no object "nope")} =
               Scene.update_object(p, "nope", %{"visible" => false})

      assert {:error, "missing role, source"} = Scene.put_object(p, %{"id" => "x"})

      assert {:error, "block: parent \"ghost\" doesn't exist"} =
               Scene.update_object(p, "block", %{"parent" => "ghost"})

      assert File.read!(Scene.path(p)) == before
    end

    test "concurrent changes don't lose each other's edits", %{tmp_dir: dir} do
      p = project(dir)

      # Five writers still contend for the same lock.
      1..5
      |> Task.async_stream(&Scene.put_object(p, obj("block_#{&1}", "fixture")),
        max_concurrency: 5,
        timeout: to_timeout(minute: 1)
      )
      |> Enum.each(fn {:ok, result} -> assert {:ok, _} = result end)

      assert length(Scene.load(p).objects) == 6
    end

    # A copy changes its destination's scene under the scene lock it took (Drafts.Copy).
    @tag spec: "clay.drafting_areas.bounded_render_lock"
    test "a change made under the scene lock leaves the lock held", %{tmp_dir: dir} do
      p = project(dir)
      test = self()

      holder =
        start_supervised!(
          {Task,
           fn ->
             Scene.hold(p, fn _replace ->
               {:ok, :changed} = Scene.change(p, fn scene -> {:ok, scene, :changed} end)
               send(test, :changed)

               receive do
                 :release -> :ok
               end
             end)
           end}
        )

      assert_receive :changed
      assert :global.trans({{Scene, p.dir}, self()}, fn -> :taken end, [node()], 0) == :aborted

      ref = Process.monitor(holder)
      send(holder, :release)
      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}
      assert :global.trans({{Scene, p.dir}, self()}, fn -> :taken end, [node()], 0) == :taken
    end

    test "a broken scene.json is reported, never overwritten", %{tmp_dir: dir} do
      p = project(dir)
      File.write!(Scene.path(p), ~s({"objects": [{"id": "a", "role": "part"}]}))

      assert {:error, ".clay/scene.json: a: source must be" <> _} = Scene.read(p)

      log =
        capture_log(fn ->
          assert %Scene{
                   objects: [%Object{id: "main", implicit?: true}],
                   error: ".clay/scene.json: " <> _
                 } = fallback = Scene.load(p)

          send(self(), {:fallback, fallback})
        end)

      assert log =~ "scene_invalid"
      assert log =~ Clay.Project.key(p)
      refute log =~ "source must be"
      assert_received {:fallback, fallback}

      assert {:error, "not saving over a broken scene.json" <> _} = Scene.save(p, fallback)

      assert {:error, ".clay/scene.json: a: source must be an object with a \"type\""} =
               Scene.put_object(p, obj("b", "part"))

      assert File.read!(Scene.path(p)) == ~s({"objects": [{"id": "a", "role": "part"}]})

      File.write!(Scene.path(p), "{nope")
      assert {:error, ".clay/scene.json: unexpected byte" <> _} = Scene.read(p)

      File.write!(
        Scene.path(p),
        Jason.encode!(%{"objects" => [obj("a", "fixture", %{"clearence" => 1})]})
      )

      assert {:error, ".clay/scene.json: a: unknown fields: clearence" <> _} = Scene.read(p)
    end
  end

  # wall > cleat (at the wall's slot) > holder (at the cleat's hook) > tape, plus a level on the cleat.
  defp pinned_project(dir) do
    project(dir,
      scene: %{
        "objects" => [
          obj("wall", "context", %{
            "transform" => %{"translate" => [0, 300, 0], "rotate" => [0, 0, 30]}
          }),
          obj("cleat", "context", %{
            "parent" => "wall",
            "anchor" => "slot",
            "transform" => %{"translate" => [20, 0, 0], "rotate" => [0, 10, 0]}
          }),
          obj("holder", "part", %{
            "parent" => "cleat",
            "anchor" => "hook",
            "transform" => %{"translate" => [1, 2, 3], "rotate" => [0, 0, -15]}
          }),
          obj("tape", "fixture", %{
            "parent" => "holder",
            "transform" => %{"translate" => [0, 0, 4]}
          }),
          obj("level", "fixture", %{
            "parent" => "cleat",
            "transform" => %{"translate" => [60, 0, 0]}
          })
        ]
      }
    )
  end

  describe "remove_object/3" do
    @rails %{
      "wall" => %{
        "slot" => Math.from_transform(%{"translate" => [0, 0, 900], "rotate" => [0, 0, 180]})
      },
      "cleat" => %{
        "hook" => Math.from_transform(%{"translate" => [5, 0, 30], "rotate" => [45, 0, 0]})
      }
    }

    test "moves children to the removed object's parent and anchor, keeping their world pose", %{
      tmp_dir: dir
    } do
      p = pinned_project(dir)
      before = Scene.load(p)

      worlds =
        for id <- ~w(holder tape level),
            into: %{},
            do: {id, Scene.world_matrix(before, id, @rails)}

      assert {:ok, _} = Scene.remove_object(p, "cleat", @rails)

      after_ = Scene.load(p)
      assert Scene.get(after_, "cleat") == nil
      assert %Object{parent: "wall", anchor: "slot"} = Scene.get(after_, "holder")
      assert %Object{parent: "wall", anchor: "slot"} = Scene.get(after_, "level")
      assert %Object{parent: "holder", anchor: nil} = Scene.get(after_, "tape")

      for {id, world} <- worlds do
        assert close?(Scene.world_matrix(after_, id, @rails), world), "#{id} moved"
      end
    end

    test "uses the last render's anchors by default", %{tmp_dir: dir} do
      p = pinned_project(dir)
      File.mkdir_p!(Path.join(dir, ".clay/out"))

      manifest = %{
        "objects" =>
          for({id, a} <- @rails, do: %{"id" => id, "anchors" => a}) ++ [%{"id" => "tape"}]
      }

      File.write!(Path.join(dir, ".clay/out/scene.json"), Jason.encode!(manifest))
      assert Scene.cached_anchors(p) == @rails

      world = Scene.world_matrix(Scene.load(p), "holder", @rails)
      assert {:ok, _} = Scene.remove_object(p, "cleat")
      assert close?(Scene.world_matrix(Scene.load(p), "holder", @rails), world)
    end

    test "children of a mated object keep their world pose and their own mate", %{tmp_dir: dir} do
      anchors = %{
        "rail" => %{"seat" => Math.from_transform(%{"translate" => [0, 0, 70]})},
        "holder" => %{
          "seat" => Math.from_transform(%{"translate" => [0, 0, 45], "rotate" => [0, 0, 20]}),
          "pocket" => Math.from_transform(%{"translate" => [0, -30, 3]})
        },
        "chisel" => %{"tip" => Math.from_transform(%{"translate" => [0, 0, 10]})}
      }

      p =
        project(dir,
          scene: %{
            "objects" => [
              obj("rail", "context", %{"transform" => %{"translate" => [0, 0, 500]}}),
              obj("holder", "part", %{"parent" => "rail", "anchor" => "seat", "at" => "seat"}),
              obj("chisel", "fixture", %{
                "parent" => "holder",
                "anchor" => "pocket",
                "at" => "tip"
              })
            ]
          }
        )

      world = Scene.world_matrix(Scene.load(p), "chisel", anchors)
      assert {:ok, _} = Scene.remove_object(p, "holder", anchors)

      assert %Object{parent: "rail", anchor: "seat", at: "tip"} =
               Scene.get(Scene.load(p), "chisel")

      assert close?(Scene.world_matrix(Scene.load(p), "chisel", anchors), world)
    end

    test "removing a root makes its children roots", %{tmp_dir: dir} do
      p = pinned_project(dir)
      world = Scene.world_matrix(Scene.load(p), "cleat", @rails)
      assert {:ok, _} = Scene.remove_object(p, "wall", @rails)
      assert %Object{parent: nil, anchor: nil} = Scene.get(Scene.load(p), "cleat")
      assert close?(Scene.world_matrix(Scene.load(p), "cleat", @rails), world)
    end
  end
end
