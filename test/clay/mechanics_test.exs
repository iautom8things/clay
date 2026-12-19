defmodule Clay.MechanicsTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Chat, Mechanics, Project, Scene}
  alias Clay.Mechanics.{Joints, Spec, Text}
  alias Clay.MCP.Tools.Mechanics, as: Tools
  alias Clay.Scene.{Joint, Math}

  setup do
    dir =
      Path.join(System.tmp_dir!(), "clay-mechanics-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)

    %{
      project: %Project{
        slug: "zt_mechanics_test_#{System.unique_integer([:positive])}",
        dir: dir,
        title: "Test",
        main: nil
      }
    }
  end

  defp box(id, size, translate, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => size},
        "transform" => %{"translate" => translate}
      },
      extra
    )
  end

  defp scene(objects, joints \\ []),
    do: Scene.from_map(%{"objects" => objects, "joints" => joints})

  defp errors(objects, joints) do
    case Scene.validate(scene(objects, joints)) do
      :ok -> []
      {:error, msg} -> String.split(msg, "; ")
    end
  end

  @tag :cut_context
  test "exact specs retain missing participants while ordinary specs keep their existing filter",
       %{project: p} do
    s =
      scene(
        [
          box("missing", [20, 20, 20], [1.123456789, 2, 3]),
          box("test", [2, 2, 2], [0, 0, 0], %{"print" => %{"test" => true}}),
          box("neighbor", [2, 2, 2], [0, 0, 0], %{"role" => "context"}),
          box("fixture", [2, 2, 2], [0, 0, 0], %{"role" => "fixture"}),
          box("unused", [2, 2, 2], [0, 0, 0], %{"role" => "fixture"})
        ],
        [
          %{
            "id" => "hold",
            "type" => "glue",
            "a" => "missing",
            "b" => "fixture",
            "purpose" => "Test"
          }
        ]
      )

    assert Clay.Mechanics.Spec.bodies(p, s) == []
    assert Enum.map(Clay.Mechanics.Spec.participants(s), & &1.id) == ~w(missing neighbor fixture)
    exact = Clay.Mechanics.Spec.build(p, s, %{}, [exact: true], %{})
    assert Enum.map(exact["bodies"], & &1["id"]) == ~w(missing neighbor fixture)
    assert Enum.all?(exact["bodies"], &(&1["accuracy"] == "exact"))
    assert hd(hd(exact["bodies"])["copies"]) == Scene.world_matrix(s, "missing", %{}, 0)
    assert hd(hd(exact["bodies"])["copies"]) |> Enum.at(3) == 1.123456789

    refute Clay.Mechanics.Spec.input_hash(p, s, %{}, []) ==
             Clay.Mechanics.Spec.input_hash(p, s, %{}, exact: true)
  end

  describe "joint validation" do
    test "reports every problem at once, each prefixed with the joint's id" do
      objects = [
        box("base", [10, 10, 10], [0, 0, 0]),
        box("lid", [10, 10, 2], [0, 0, 10]),
        %{
          "id" => "wall",
          "role" => "context",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [1, 1, 1]}
        }
      ]

      joints = [
        %{"id" => "a", "type" => "glue", "a" => "wall", "b" => "lid", "purpose" => "x"},
        %{"id" => "b", "type" => "bolt", "a" => "lid", "b" => "nothing"},
        %{
          "id" => "c",
          "type" => "slide",
          "a" => "lid",
          "b" => "base",
          "purpose" => "x",
          "travel" => [5, 1],
          "retained_by" => "d"
        },
        %{
          "id" => "d",
          "type" => "snap",
          "a" => "base",
          "b" => "lid",
          "purpose" => "x",
          "flex" => %{"body" => "lid", "length" => -1, "material" => "petg"}
        },
        %{
          "id" => "e",
          "type" => "rests",
          "a" => "lid",
          "b" => "base",
          "purpose" => "x",
          "axis" => [0, 0, 0],
          "colour" => 1
        },
        %{
          "id" => "f",
          "type" => "thread",
          "a" => "lid",
          "b" => "base",
          "purpose" => "x",
          "pitch" => 0
        },
        %{
          "id" => "g",
          "type" => "glue",
          "a" => "lid",
          "b" => "base",
          "purpose" => "x",
          "pitch" => 2
        }
      ]

      errors = errors(objects, joints)

      for expected <- [
            "a: a (wall) is context, which can only be b",
            ~s(b: unknown type "bolt"),
            ~s(b: b "nothing" is not an object in the scene),
            "b: missing purpose",
            "c: travel must be [min, max] with min <= max",
            "c: a slide needs axis, or a motion path on lid to take it from",
            "c: retained_by d holds base, not lid",
            "d: flex length must be a positive number (mm)",
            "d: flex material petg isn't what lid prints in (pla)",
            "e: axis doesn't apply to a rests joint",
            "e: axis must be three numbers, not all zero",
            "e: unknown fields colour",
            "f: a thread needs axis",
            "f: a thread needs origin",
            "f: pitch must be a number of mm per turn, not 0",
            "f: a thread needs travel",
            "g: pitch doesn't apply to a glue joint"
          ] do
        assert Enum.any?(errors, &String.starts_with?(&1, expected)),
               "missing #{inspect(expected)} in #{inspect(errors)}"
      end
    end

    test "compliant joints: flexure, kinds, springs, hints and the connector rule" do
      objects = [
        box("left", [10, 10, 10], [0, 0, 0]),
        box("right", [10, 10, 10], [0, 0, 10]),
        box("pin", [2, 2, 8], [4, 4, 6]),
        box("case", [10, 10, 2], [20, 0, 0])
      ]

      ok = [
        %{
          "id" => "pin_in_left",
          "type" => "snap",
          "a" => "pin",
          "b" => "left",
          "axis" => [0, 0, -1],
          "flex" => %{"body" => "pin"},
          "purpose" => "x"
        },
        %{
          "id" => "right_on_pin",
          "type" => "snap",
          "a" => "right",
          "b" => "pin",
          "flex" => %{"body" => "pin", "axis" => [0, 0, 1], "cycles" => 50},
          "purpose" => "x"
        },
        %{
          "id" => "hinge",
          "type" => "flexure",
          "a" => "case",
          "axis" => [1, 0, 0],
          "origin" => [0, 5, 1],
          "travel" => [0, 180],
          "flex" => %{"body" => "case", "kind" => "living_hinge", "cycles" => 1000},
          "purpose" => "x"
        },
        %{
          "id" => "fins",
          "type" => "press",
          "a" => "right",
          "b" => "case",
          "flex" => %{"body" => "case", "kind" => "fins"},
          "purpose" => "x"
        },
        %{
          "id" => "push",
          "type" => "spring",
          "a" => "right",
          "b" => "case",
          "axis" => [1, 0, 0],
          "flex" => %{"body" => "case", "kind" => "spring"},
          "purpose" => "x"
        }
      ]

      assert errors(objects, ok) == []

      bad = [
        %{
          "id" => "halves",
          "type" => "snap",
          "a" => "right",
          "b" => "left",
          "flex" => %{"body" => "pin"},
          "purpose" => "x"
        },
        %{
          "id" => "h2",
          "type" => "flexure",
          "a" => "case",
          "flex" => %{"body" => "case", "kind" => "living_hinge"},
          "purpose" => "x"
        },
        %{
          "id" => "k",
          "type" => "snap",
          "a" => "pin",
          "b" => "left",
          "flex" => %{"body" => "pin", "kind" => "fins", "deflection" => 0},
          "purpose" => "x"
        },
        %{
          "id" => "sp",
          "type" => "spring",
          "a" => "right",
          "b" => "case",
          "axis" => [1, 0, 0],
          "purpose" => "x"
        },
        %{
          "id" => "pr",
          "type" => "press",
          "a" => "right",
          "b" => "case",
          "flex" => %{"body" => "case"},
          "purpose" => "x"
        }
      ]

      errors = errors(objects, bad)

      for expected <- [
            "halves: flex body pin is neither a nor b. A connector that clicks into two parts needs a snap joint to each: pin into left (a: pin, b: left) and right onto pin (a: right, b: pin), both with flex body pin.",
            "h2: a living hinge needs axis",
            "h2: a living hinge needs origin",
            "h2: a living hinge needs travel",
            ~s[k: flex kind "fins" doesn't fit a snap joint (cantilever, annular, clip, torsion)],
            "k: flex deflection must be a positive number (mm)",
            "sp: a spring joint needs hardware",
            "pr: flex needs kind for a press joint (fins, crush_ribs)"
          ] do
        assert Enum.any?(errors, &String.starts_with?(&1, expected)),
               "missing #{inspect(expected)} in #{inspect(errors)}"
      end

      # a part glued to an end may carry the flex
      glued =
        [hd(bad), %{"id" => "g", "type" => "glue", "a" => "pin", "b" => "left", "purpose" => "x"}]

      assert errors(objects, glued) == []

      # resolve fills kind and repeat only
      objs = Enum.map(objects, &Clay.Scene.Object.from_map/1)

      assert Joint.resolve(hd(ok), objs)["flex"] == %{
               "body" => "pin",
               "kind" => "cantilever",
               "repeat" => false
             }

      assert Joint.resolve(Enum.at(ok, 2), objs)["flex"]["repeat"] == true
    end

    test "takes a slide's axis and travel, and a hinge's angle, from a's motion path" do
      objects =
        for o <- [
              box("frame", [10, 10, 10], [0, 0, 0]),
              box("tray", [8, 8, 2], [0, 0, 1], %{
                "motion" => %{"path" => [%{"translate" => [0, -160, 0]}]}
              }),
              box("lid", [8, 8, 2], [0, 0, 10], %{
                "motion" => %{"path" => [%{"rotate" => [-110, 0, 0]}]}
              })
            ],
            do: Clay.Scene.Object.from_map(o)

      slide =
        Joint.resolve(%{"id" => "s", "type" => "slide", "a" => "tray", "b" => "frame"}, objects)

      assert slide["axis"] == [0.0, -1.0, 0.0]
      assert slide["travel"] == [0, 160.0]

      assert {slide["removable"], slide["retained_by"], slide["from_path"]} ==
               {false, "none", true}

      hinge =
        Joint.resolve(
          %{
            "id" => "h",
            "type" => "hinge",
            "a" => "lid",
            "b" => "frame",
            "axis" => [-1, 0, 0],
            "origin" => [0, 0, 0]
          },
          objects
        )

      assert hinge["travel"] == [0, 110.0]

      rests =
        Joint.resolve(%{"id" => "r", "type" => "rests", "a" => "tray", "b" => "frame"}, objects)

      assert rests["removable"] == true
    end
  end

  describe "joints in a scene" do
    test "put, describe and remove; removing a retainer clears retained_by", %{project: project} do
      :ok =
        Scene.save(
          project,
          scene([box("frame", [10, 10, 10], [0, 0, 0]), box("tray", [8, 8, 2], [0, 0, 1])])
        )

      assert {:ok, _} =
               Joints.put(project, %{
                 "id" => "click",
                 "type" => "detent",
                 "a" => "tray",
                 "b" => "frame",
                 "purpose" => "It clicks.",
                 "flex" => %{
                   "body" => "frame",
                   "length" => 20,
                   "thickness" => 2,
                   "width" => 5,
                   "deflection" => 1,
                   "axis" => [0, 1, 0],
                   "bend" => [0, 0, -1]
                 }
               })

      assert {:ok, _} =
               Joints.put(project, %{
                 "id" => "slide",
                 "type" => "slide",
                 "a" => "tray",
                 "b" => "frame",
                 "axis" => [0, -1, 0],
                 "travel" => [0, 80],
                 "removable" => true,
                 "retained_by" => "click",
                 "purpose" => "It slides out the front.",
                 "nonsense" => nil
               })

      assert Joints.describe(Scene.load(project)) == [
               "click detent tray on frame, frame bends (cantilever, reused; hints: deflection 1, length 20, thickness 2, width 5 mm)",
               "slide slide tray on frame, -Y 0..80 mm, removable, retained by click"
             ]

      assert Joints.unheld(Scene.load(project)) == []

      assert {:error, msg} =
               Joints.put(project, %{
                 "id" => "bad",
                 "type" => "glue",
                 "a" => "tray",
                 "b" => "frame"
               })

      assert msg =~ "bad: missing purpose"

      assert :ok = Joints.remove(project, "click")
      assert [%{"id" => "slide"} = slide] = Scene.load(project).joints
      refute Map.has_key?(slide, "retained_by")
      assert {:error, "no joint click" <> _} = Joints.remove(project, "click")
    end

    test "a slide or hinge without a motion path gets one played from the joint", %{
      project: project
    } do
      :ok =
        Scene.save(
          project,
          scene([box("frame", [10, 10, 10], [0, 0, 0]), box("tray", [8, 8, 2], [0, 0, 1])])
        )

      slide = %{
        "id" => "s",
        "type" => "slide",
        "a" => "tray",
        "b" => "frame",
        "axis" => [0, -2, 0],
        "travel" => [0, 80],
        "purpose" => "It slides out the front."
      }

      assert {:ok, joint} = Joints.put(project, slide)
      assert Joints.ensure_motion(project, joint) =~ "tray now has a motion path"

      assert Scene.get(Scene.load(project), "tray").motion == %{
               "path" => [%{"translate" => [0.0, -80.0, 0.0]}]
             }

      # one it already has is kept
      assert Joints.ensure_motion(project, %{slide | "travel" => [0, 10]}) == nil

      # a hinge opens about its own axis line: 180° about -X through y = -3.5, z = 3.5
      hinge = %{"type" => "hinge", "axis" => [-1, 0, 0], "origin" => [0, -3.5, 3.5]}
      %{"path" => path} = motion = Joints.motion_path(Map.put(hinge, "travel", [0, 180]))
      assert length(path) == 12
      assert hd(path)["rotate"] == [-15.0, 0.0, 0.0]
      on_axis = Math.transform_point(Scene.motion_matrix(motion, 1.0), [0, -3.5, 3.5])
      assert Math.close?(on_axis, [0, -3.5, 3.5], 1.0e-3)
      tip = Math.transform_point(Scene.motion_matrix(motion, 0.5), [0, 10, 3.5])
      assert Math.close?(tip, [0, -3.5, -10], 1.0e-3)

      # a right-hand thread unscrews: turning back about +Z while it backs out 4 mm a turn
      thread = %{"type" => "thread", "axis" => [0, 0, 1], "origin" => [0, 0, 0], "pitch" => 4}
      %{"path" => path} = motion = Joints.motion_path(Map.put(thread, "travel", [0, 720]))
      assert length(path) == 48
      assert hd(path)["rotate"] == [0.0, 0.0, -15.0]
      off = Math.transform_point(Scene.motion_matrix(motion, 1.0), [10, 0, 0])
      assert Math.close?(off, [10, 0, -8], 1.0e-3)
      half = Math.transform_point(Scene.motion_matrix(motion, 0.125), [10, 0, 0])
      assert Math.close?(half, [0, -10, -1], 1.0e-3)
    end

    test "parts that nothing holds: being what a slide runs on doesn't count", %{project: project} do
      objects = [
        box("base", [10, 10, 10], [0, 0, 0]),
        box("tray", [8, 8, 2], [0, 0, 10]),
        box("spring", [2, 8, 1], [0, 0, 9])
      ]

      joints = [
        %{
          "id" => "s",
          "type" => "slide",
          "a" => "tray",
          "b" => "base",
          "axis" => [0, 1, 0],
          "purpose" => "x"
        },
        %{
          "id" => "c",
          "type" => "detent",
          "a" => "tray",
          "b" => "spring",
          "purpose" => "x",
          "flex" => %{
            "body" => "spring",
            "length" => 8,
            "thickness" => 1,
            "width" => 2,
            "deflection" => 0.5,
            "axis" => [0, 1, 0],
            "bend" => [0, 0, -1]
          }
        }
      ]

      :ok = Scene.save(project, scene(objects, joints))
      assert Joints.unheld(Scene.load(project)) == [{"spring", "part"}]
    end
  end

  describe "text" do
    @tag spec: "clay.print_flow.advice"
    test "says every issue with its code and fix, the joints, the steps, and always the last line" do
      report = %{
        "summary" => "1 error, 1 warning. 2 parts, 1 hardware, 2 joints; assembles in 3 steps.",
        "issues" => [
          %{
            "code" => "free",
            "severity" => "error",
            "state" => "tray removed",
            "message" => "detent: with tray removed, nothing holds it down.",
            "fix" => "Glue the root."
          },
          %{
            "code" => "loose",
            "severity" => "warning",
            "state" => "rest",
            "message" => "detent: it moves 1.0 mm.",
            "fix" => nil
          }
        ],
        "joints" => [
          %{
            "id" => "click",
            "status" => "ok",
            "flex" => %{"strain" => 0.0049, "limit" => 0.01, "push_n" => 2.6}
          },
          %{"id" => "fix", "status" => "unverified", "checks" => []}
        ],
        "sequence" => %{
          "ok" => true,
          "steps" => [
            %{
              "n" => 1,
              "objects" => ["base"],
              "action" => "place",
              "base" => true,
              "direction" => nil
            },
            %{
              "n" => 2,
              "objects" => ["detent"],
              "action" => "glue",
              "direction" => [0, 1, 0],
              "then" => %{"direction" => [0, 0, -1], "distance_mm" => 8}
            },
            %{
              "n" => 3,
              "objects" => ["roof"],
              "action" => "screw",
              "direction" => [-0.7071, 0, -0.7071]
            }
          ]
        }
      }

      assert Text.check("feeder", report) ==
               """
               Assembly check of feeder: 1 error, 1 warning. 2 parts, 1 hardware, 2 joints.
               Errors:
               1. detent: with tray removed, nothing holds it down. [free, tray removed] Fix: glue the root.
               Warnings:
               2. detent: it moves 1.0 mm. [loose, rest]
               Joints: click ok (strain 0.5 % of 1 %, 2.6 N to push); fix not verified.
               Assembles in 3 steps: 1 base (base); 2 detent goes in from the front, then down 8 mm (glue); 3 roof screws in from the top right.
               Findings are advice. Report them once and export when asked, even with open findings; explain each moving part's job in the guide.\
               """
    end
  end

  describe "compliant text" do
    test "a measured joint reads as one clause, and snap steps say into, onto and in the hand" do
      pin = %{
        "body" => "stand_pin",
        "kind" => "cantilever",
        "catches" => 2,
        "length_mm" => 7.1,
        "deflection_mm" => 0.25,
        "strain" => 0.0168,
        "limit" => 0.02,
        "basis" => "once",
        "push_n" => 10.6,
        "pull_n" => 20.4
      }

      hinge = %{
        "kind" => "living_hinge",
        "thickness_mm" => 0.5,
        "length_mm" => 14,
        "angle_deg" => 180,
        "strain" => 0.006,
        "limit" => 0.0072,
        "basis" => "cycles 1000",
        "material" => "petg"
      }

      assert Text.flex(pin) ==
               "stand_pin: 2 prongs 7.1 mm, bends 0.25 mm, 1.7 % of 2.0 % once at the tight end, 10.6 N in, 20.4 N out"

      assert Text.flex(hinge) ==
               "living hinge 0.5 mm x 14 mm web, 180°, 0.6 % of 0.7 % for 1,000 folds, PETG"

      steps = [
        %{
          "n" => 2,
          "objects" => ["stand_pin"],
          "action" => "snap",
          "direction" => [0, 0, -1],
          "to" => ["stand"],
          "into" => true,
          "joints" => ["pin_in_stand"],
          "catches" => [%{"joint" => "pin_in_stand", "count" => 2}],
          "force_n" => 10.6
        },
        %{
          "n" => 3,
          "objects" => ["snap_pin_1"],
          "action" => "snap",
          "direction" => [0, 0.5736, -0.8192],
          "to" => ["ball_left"],
          "into" => true,
          "bench" => "ball_left",
          "joints" => ["pin1_in_bottom"],
          "force_n" => 10.6
        },
        %{
          "n" => 5,
          "objects" => ["ball_left", "snap_pin_1", "snap_pin_2"],
          "with" => ["snap_pin_1", "snap_pin_2"],
          "action" => "snap",
          "direction" => [0, 0, -1],
          "to" => ["stand_pin"],
          "into" => false,
          "joints" => ["ball_on_pin"],
          "force_n" => 10.6
        },
        %{
          "n" => 6,
          "objects" => ["ball_right"],
          "action" => "snap",
          "direction" => [0, 0.5736, -0.8192],
          "to" => ["snap_pin_1", "snap_pin_2"],
          "into" => false,
          "joints" => ["top_on_pin1", "top_on_pin2"],
          "catches" => [
            %{"joint" => "top_on_pin1", "count" => 2},
            %{"joint" => "top_on_pin2", "count" => 2}
          ],
          "force_n" => 21.2
        }
      ]

      assert Enum.map(steps, &Text.step/1) == [
               "2 stand_pin snaps into stand from the top (10.6 N)",
               "3 snap_pin_1 snaps into ball_left from the top front, in the hand (10.6 N)",
               "5 ball_left, with snap_pin_1 and snap_pin_2 in it, snaps onto stand_pin from the top (10.6 N)",
               "6 ball_right snaps onto snap_pin_1 and snap_pin_2 from the top front (4 catches, 21.2 N)"
             ]
    end
  end

  describe "the report" do
    test "goes stale when a carve is added without a render, and not when one is renamed", %{
      project: project
    } do
      :ok = Scene.save(project, scene([box("base", [40, 40, 10], [0, 0, 0])]))

      # A report of the scene as it is now, as a check would leave it.
      checked = fn ->
        hash = Spec.input_hash(project, Scene.load(project), Scene.cached_anchors(project), [])
        File.mkdir_p!(Path.dirname(Mechanics.report_path(project)))
        File.write!(Mechanics.report_path(project), Jason.encode!(%{"input_hash" => hash}))
      end

      checked.()
      assert %{"stale" => false} = Mechanics.report(project)

      {:ok, _} =
        Scene.put_object(project, %{
          "id" => "base_hole",
          "name" => "Hole",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "base",
          "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 6, "h" => 3}
        })

      assert %{"stale" => true} = Mechanics.report(project)

      checked.()
      {:ok, _} = Scene.update_object(project, "base_hole", %{"name" => "Vent"})
      assert %{"stale" => false} = Mechanics.report(project)
    end
  end

  describe "the check, for real" do
    @describetag :openscad

    test "finds a block nothing holds, caches the report, and goes stale on change", %{
      project: project
    } do
      :ok =
        Scene.save(
          project,
          scene([box("base", [40, 40, 10], [0, 0, 0]), box("block", [10, 10, 10], [0, 0, 10])])
        )

      assert Mechanics.applies?(Scene.load(project))
      Phoenix.PubSub.subscribe(Clay.PubSub, Chat.topic(Clay.Project.key(project)))

      assert {:ok, report} = Mechanics.check(project)
      assert_receive {:mechanics, %{"input_hash" => hash}}
      assert report["ground"] == ["base"]
      assert Enum.any?(report["issues"], &(&1["code"] == "free" and &1["objects"] == ["block"]))
      assert Enum.any?(report["issues"], &(&1["code"] == "unjoined"))
      assert %{"stale" => false, "input_hash" => ^hash} = Mechanics.report(project)
      assert {:ok, %{"cached" => true}} = Mechanics.check(project)

      %{content: [%{text: text} | _]} =
        Tools.run(
          "joint",
          %{
            "id" => "sits",
            "type" => "rests",
            "a" => "block",
            "b" => "base",
            "purpose" => "It sits on the base.",
            "render" => false
          },
          project
        )

      assert text =~ "Joint sits: rests block on base."
      assert %{"stale" => true} = Mechanics.report(project)

      %{content: [%{text: text} | images], isError: false} =
        Tools.run("check_assembly", %{}, project)

      assert text =~ "Assembly check of #{project.slug}: 1 warning."
      assert text =~ "[gravity_only, rest]"
      assert text =~ "Assembles in 2 steps: 1 base (base); 2 block drops in from the top."
      assert String.contains?(text, "Findings are advice. Report them once and export when asked")
      assert length(images) == 2
      assert File.regular?(Path.join(project.dir, ".clay/out/mechanics/issue_1.png"))
    end
  end
end
