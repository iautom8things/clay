defmodule Clay.MCP.ToolsTest do
  # shared: application config plugins_dir, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :mcp

  alias Clay.Chat
  alias Clay.MCP.Tools
  alias Clay.Project
  alias Clay.Projects
  alias Clay.Scene
  alias Clay.Scene.Math

  @box %{"type" => "primitive", "shape" => "box", "size" => [80, 40, 85]}

  # Its own workspace per test and per run: other checkouts run these tests at the same time.
  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_mcp_tools_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.History.settle()
      File.rm_rf(tmp)
    end)

    File.mkdir_p!(Path.join(tmp, "zt_tools/.clay/out"))
    File.write!(Path.join(tmp, "zt_tools/zt_tools.scad"), "cube(10);\n")
    %{project: Projects.get!("zt_tools")}
  end

  defp call(name, args), do: Tools.call(name, Map.put(args, "render", false), "zt_tools")

  defp text(%{content: [%{text: text} | _]}), do: text

  # The last render's manifest, which is where sizes and anchors come from.
  defp manifest(project, objects) do
    File.write!(
      Project.path(project, "out/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => objects})
    )
  end

  test "every tool has a valid object schema whose required fields exist" do
    tools = Tools.definitions()
    assert length(tools) == length(Enum.uniq_by(tools, & &1.name))

    for %{name: name, inputSchema: schema} <- tools do
      assert schema.type == "object", name

      assert Enum.all?(schema.required, &Map.has_key?(schema.properties, String.to_atom(&1))),
             name
    end
  end

  test "matte PLA is selectable through the object and joint tools", %{project: project} do
    definitions = Map.new(Tools.definitions(), &{&1.name, &1.inputSchema})

    assert "pla_matte" in definitions["add_object"].properties.print.properties.material.enum
    assert "pla_matte" in definitions["joint"].properties.flex.properties.material.enum

    assert %{isError: false} =
             call("add_object", %{
               "id" => "matte_pin",
               "role" => "part",
               "source" => @box,
               "print" => %{"material" => "pla_matte"}
             })

    assert Scene.get(Scene.load(project), "matte_pin").print["material"] == "pla_matte"
  end

  # Plugins are data behind three fixed tools (docs/PLUGINS.md 5): Codex
  # handles a changing or long tool list badly, so adding plugins never adds tools.
  test "plugins reach the agent through three tools, whatever is installed" do
    names = Enum.map(Tools.definitions(), & &1.name)

    assert Enum.filter(names, &String.starts_with?(&1, "plugin")) ==
             ~w(plugins_search plugin_describe plugin_run)

    # 44 since show_user (2026-10-04): every user action has a tool (Clay.MCP.Parity).
    # 47 since laser cutting (docs/LASER.md 6): laser_materials, laser_check, export_laser.
    # 48 since stored connector replacements (docs/ASSEMBLY.md 4.6): reprint_connector.
    # 49 with working notes in the local drafting area.
    # 54 with separate drafts and copying.
    # 55 with list_comparisons.
    # 56 with take_proposal (owner mode).
    assert length(names) == 56
    assert Enum.map(Clay.MCP.Tools.Plugins.definitions(), & &1.name) == Enum.take(names, -3)
  end

  test "add_object writes the code of a new part and refuses an id that exists", %{
    project: project
  } do
    code = "include <.clay/clay.scad>\ncube(10);\n"

    assert %{isError: false} =
             call("add_object", %{
               "id" => "holder",
               "role" => "part",
               "source" => %{"type" => "scad"},
               "code" => code
             })

    assert File.read!(Path.join(project.dir, "holder.scad")) == code

    assert %{"type" => "scad", "file" => "holder.scad"} =
             Scene.get(Scene.load(project), "holder").source

    assert %{isError: true} =
             result = call("add_object", %{"id" => "holder", "role" => "part", "source" => @box})

    assert text(result) =~ "update_object"
  end

  test "a bad motion preset changes nothing, even sent as a JSON string literal", %{
    project: project
  } do
    assert %{isError: false} =
             call("add_object", %{"id" => "tape", "role" => "fixture", "source" => @box})

    assert %{isError: true} =
             result =
             call("update_object", %{
               "id" => "tape",
               "name" => "renamed",
               "clearance" => 0.8,
               "motion" => ~s("bogus")
             })

    assert text(result) =~ ~s(Unknown motion preset "bogus"; nothing was changed)
    assert %{name: "tape", clearance: 0.4} = Scene.get(Scene.load(project), "tape")

    # A failed add leaves the id free, so the corrected retry works.
    assert %{isError: true} =
             call("add_object", %{
               "id" => "box",
               "role" => "fixture",
               "source" => @box,
               "motion" => "up"
             })

    assert %{isError: false} =
             call("add_object", %{
               "id" => "box",
               "role" => "fixture",
               "source" => @box,
               "motion" => "none"
             })
  end

  test "update_object changes one library param and keeps the others", %{project: project} do
    source = %{
      "type" => "library",
      "name" => "tape_measure",
      "params" => %{"width" => 80, "height" => 85}
    }

    call("add_object", %{"id" => "tape", "role" => "fixture", "source" => source})

    assert %{isError: false} =
             call("update_object", %{"id" => "tape", "source" => %{"params" => %{"width" => 82}}})

    assert %{"params" => %{"width" => 82, "height" => 85}} =
             Scene.get(Scene.load(project), "tape").source
  end

  test "pin keeps the world pose under a moved, turned parent anchor", %{project: project} do
    pocket = Math.from_transform(%{"translate" => [0, 5, 2.4], "rotate" => [0, 0, 30]})
    manifest(project, [%{"id" => "holder", "anchors" => %{"pocket" => pocket}}])
    anchors = Scene.cached_anchors(project)

    call("add_object", %{
      "id" => "holder",
      "role" => "part",
      "source" => @box,
      "transform" => %{"translate" => [100, 0, 50], "rotate" => [90, 0, 45]}
    })

    call("add_object", %{
      "id" => "tape",
      "role" => "fixture",
      "source" => @box,
      "transform" => %{"translate" => [3, 4, 5], "rotate" => [0, 10, 0]}
    })

    before = Scene.world_matrix(Scene.load(project), "tape", anchors)

    assert %{isError: false} =
             call("pin", %{"id" => "tape", "to" => "holder", "anchor" => "pocket"})

    scene = Scene.load(project)
    assert %{parent: "holder", anchor: "pocket"} = Scene.get(scene, "tape")
    assert Math.close?(Scene.world_matrix(scene, "tape", anchors), before, 1.0e-4)

    assert %{isError: false} =
             call("pin", %{
               "id" => "tape",
               "to" => "holder",
               "anchor" => "pocket",
               "transform" => %{}
             })

    scene = Scene.load(project)

    assert Math.close?(
             Scene.world_matrix(scene, "tape", anchors),
             Scene.world_matrix(scene, "holder", anchors) |> Math.multiply(pocket),
             1.0e-6
           )
  end

  test "pin with `at` mates the object's own anchor onto the parent's anchor", %{project: project} do
    seat = Math.from_transform(%{"translate" => [0, 9.5, 70], "rotate" => [0, 0, 0]})
    hook = Math.from_transform(%{"translate" => [0, 30, 95], "rotate" => [0, 0, 180]})

    call("add_object", %{
      "id" => "rail",
      "role" => "context",
      "source" => @box,
      "transform" => %{"translate" => [0, 200, 0]}
    })

    call("add_object", %{"id" => "holder", "role" => "part", "source" => @box})

    manifest(project, [
      %{"id" => "rail", "anchors" => %{"seat" => seat}},
      %{"id" => "holder", "anchors" => %{"hook" => hook}}
    ])

    anchors = Scene.cached_anchors(project)

    assert %{isError: false} =
             call("pin", %{"id" => "holder", "to" => "rail", "anchor" => "seat", "at" => "hook"})

    scene = Scene.load(project)

    assert Math.close?(
             Scene.world_matrix(scene, "holder", anchors) |> Math.multiply(hook),
             Scene.world_matrix(scene, "rail", anchors) |> Math.multiply(seat),
             1.0e-6
           )

    # The mate is kept, so a slider that moves the holder's own hook moves the holder.
    assert %{at: "hook", transform: %{"translate" => [0, 0, 0]}} = Scene.get(scene, "holder")
    lower = Math.from_transform(%{"translate" => [0, 30, 110], "rotate" => [0, 0, 180]})
    moved = put_in(anchors, ["holder", "hook"], lower)

    assert Math.close?(
             Scene.world_matrix(scene, "holder", moved) |> Math.multiply(lower),
             Scene.world_matrix(scene, "rail", moved) |> Math.multiply(seat),
             1.0e-6
           )
  end

  test "scene flags a missing anchor only once the parent has rendered", %{project: project} do
    call("add_object", %{"id" => "holder", "role" => "part", "source" => @box})

    call("add_object", %{
      "id" => "tape",
      "role" => "fixture",
      "source" => @box,
      "parent" => "holder",
      "anchor" => "pocket"
    })

    refute text(call("scene", %{})) =~ "doesn't publish"

    box = %{"min" => [-40, -20, 0], "max" => [40, 20, 85], "size" => [80, 40, 85]}
    manifest(project, [%{"id" => "holder", "bbox" => box, "anchors" => %{}}])
    assert text(call("scene", %{})) =~ "holder doesn't publish pocket"
  end

  @tag spec: "clay.studio_shell.motion_tool"
  test "a motion's result tells the agent the user plays it with Motion; removing one doesn't" do
    call("add_object", %{"id" => "tape", "role" => "fixture", "source" => @box})

    set = text(call("set_motion", %{"id" => "tape", "path" => [%{"translate" => [0, 0, 50]}]}))
    assert set =~ "Motion set. The user plays it by tapping Motion under the model."

    removed = text(call("set_motion", %{"id" => "tape", "preset" => "none"}))
    assert removed =~ "Motion removed."
    refute removed =~ "Motion under the model"
  end

  @tag :openscad
  test "the lift preset moves a turned fixture straight up by its height plus 10 mm", %{
    project: project
  } do
    manifest(project, [
      %{
        "id" => "tape",
        "bbox" => %{"min" => [-40, -20, 0], "max" => [40, 20, 85], "size" => [80, 40, 85]}
      }
    ])

    # Lying on its back: its own Y (40 deep) points up.
    call("add_object", %{
      "id" => "tape",
      "role" => "fixture",
      "source" => @box,
      "transform" => %{"rotate" => [90, 0, 0]}
    })

    assert %{isError: false} = call("set_motion", %{"id" => "tape", "preset" => "lift"})
    scene = Scene.load(project)
    [x0, y0, z0] = Math.transform_point(Scene.world_matrix(scene, "tape", %{}, 0.0), [0, 0, 0])
    [x1, y1, z1] = Math.transform_point(Scene.world_matrix(scene, "tape", %{}, 1.0), [0, 0, 0])
    assert Math.close?([x1 - x0, y1 - y0, z1 - z0], [0, 0, 50], 1.0e-6)
  end

  test "ask_user shows picture options as cards and refuses a picture that isn't there", %{
    project: project
  } do
    File.mkdir_p!(Project.path(project, "out/variants"))
    File.write!(Project.path(project, "out/variants/1_1.png"), "png")

    options = [
      %{"label" => "Tongue", "image" => ".clay/out/variants/1_1.png", "detail" => "No screws."},
      %{"label" => "Screw holes"},
      "Neither"
    ]

    assert %{isError: false} =
             call("ask_user", %{"question" => "Which lock?", "options" => options})

    assert [%{"kind" => "question", "options" => stored}] = Chat.history(project)

    assert stored == [
             %{
               "label" => "Tongue",
               "image" => ".clay/out/variants/1_1.png",
               "detail" => "No screws."
             },
             "Screw holes",
             "Neither"
           ]

    missing = [%{"label" => "A", "image" => ".clay/out/looks/gone.png"}, "B"]

    assert %{isError: true} =
             result = call("ask_user", %{"question" => "Which?", "options" => missing})

    assert text(result) =~ "nothing was asked"
    assert length(Chat.history(project)) == 1
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 15)
  test "variants render each option on a scratch copy, anchors and pockets included", %{
    project: project
  } do
    code = """
    include <.clay/clay.scad>
    /* [Size] */
    // Floor under the pocket
    floor_t = 3; // [1:20]
    clay_anchor("pocket", [0, 0, floor_t]);
    difference() {
      translate([-10, -10, 0]) cube([20, 20, floor_t + 10]);
      clay_negative("peg");
    }
    """

    peg = %{"type" => "primitive", "shape" => "box", "size" => [8, 8, 12]}

    call("add_object", %{
      "id" => "holder",
      "role" => "part",
      "source" => %{"type" => "scad"},
      "code" => code
    })

    call("add_object", %{
      "id" => "peg",
      "role" => "fixture",
      "source" => peg,
      "parent" => "holder",
      "anchor" => "pocket"
    })

    files = [Path.join(project.dir, "holder.scad"), Scene.path(project)]
    before = Enum.map(files, &File.read!/1)

    options = [
      %{"label" => "Thin", "params" => %{"floor_t" => 3}},
      %{"label" => "Thick", "params" => %{"floor_t" => 8}}
    ]

    assert %{isError: false, content: [%{text: summary} | images]} =
             Tools.call("variants", %{"object" => "holder", "options" => options}, "zt_tools")

    assert Enum.map(files, &File.read!/1) == before
    assert length(images) == 2

    [thin, thick] =
      for label <- ["Thin", "Thick"] do
        [_, size, cm3, image] =
          Regex.run(
            ~r/#{label} \(.*?\): holder ([\d. x]+) mm, ([\d.]+) cm³\. Image: (\S+)/,
            summary
          )

        assert File.regular?(Path.join(project.dir, image))
        {size, String.to_float(cm3)}
      end

    assert {"20 x 20 x 13", _} = thin
    assert {"20 x 20 x 18", _} = thick

    # The pocket follows the anchor up, so only the solid floor grows: 20 x 20 x 5 mm.
    # Left at the old anchor it would sit 5 mm deeper in the taller body, 0.19 cm³ less.
    assert_in_delta elem(thick, 1) - elem(thin, 1), 2.0, 0.05

    assert Path.wildcard(Project.path(project, "out/variants/work_*")) == []
  end

  test "set_params sets what a template part holds, and only objects that exist", %{
    project: project
  } do
    code =
      "include <.clay/clay.scad>\nholds = [];  // fixture ids\n/* [Size] */\nw = 10; // [1:50]\n"

    call("add_object", %{
      "id" => "board",
      "role" => "part",
      "source" => %{"type" => "scad"},
      "code" => code
    })

    call("add_object", %{"id" => "chisel", "role" => "fixture", "source" => @box})

    assert %{isError: false} =
             call("set_params", %{
               "object" => "board",
               "values" => %{"holds" => ["chisel"], "w" => 12}
             })

    assert File.read!(Path.join(project.dir, "board.scad")) =~
             ~s(holds = ["chisel"];  // fixture ids\n/* [Size] */\nw = 12;)

    assert %{isError: true} =
             result =
             call("set_params", %{"object" => "board", "values" => %{"holds" => ["gouge"]}})

    assert text(result) =~ ~s(no object "gouge")
    assert File.read!(Path.join(project.dir, "board.scad")) =~ ~s(holds = ["chisel"];)

    before = File.read!(Path.join(project.dir, "board.scad"))

    assert %{isError: true} =
             call("set_params", %{
               "object" => "board",
               "values" => %{"holds" => [], "unknown" => 12}
             })

    assert File.read!(Path.join(project.dir, "board.scad")) == before
  end

  @tag spec: "clay.history.restore_and_undo"
  test "a queued MCP code update resolves the current source under History", %{project: p} do
    source = "cube(10);\n"
    replacement = "cube(37);\n"
    File.write!(Path.join(p.dir, "replacement.scad"), source)
    parent = self()
    dir = p.dir

    Clay.History.hold(p, "user", fn _save ->
      editor =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :edit ->
                 result = call("update_object", %{"id" => "main", "code" => replacement})
                 send(parent, {:edit_result, result})
             end
           end}
        )

      :erlang.trace(editor, true, [:send])
      send(editor, :edit)

      assert_receive {:trace, ^editor, :send,
                      {:"$gen_call", _, {:set_lock, {{Clay.History, ^dir}, ^editor}}}, _},
                     10_000

      :erlang.trace(editor, false, [:send])
      assert File.read!(Path.join(dir, p.main)) == source
      refute_received {:edit_result, _}

      assert {:ok, _} =
               Scene.update_object(p, "main", %{"source" => %{"file" => "replacement.scad"}})
    end)

    assert_receive {:edit_result, %{isError: false}}, 10_000
    assert File.read!(Path.join(dir, p.main)) == source
    assert File.read!(Path.join(dir, "replacement.scad")) == replacement
  end

  test "a traced chisel is uneven: its far side stays as traced until set_params changes its sides",
       %{project: project} do
    # The phone 300 mm above the mat's centre; the tool lay 67 mm from it.
    File.mkdir_p!(Project.path(project, "traces/1700000000000"))

    File.write!(
      Project.path(project, "traces/1700000000000/outlines.json"),
      Jason.encode!(%{
        "paper" => "letter",
        "camera" => %{"height_mm" => 300.0, "tilt_deg" => 0.0, "nadir" => [0.0, 0.0]},
        "objects" => [
          %{
            "id" => "t1",
            "points" => [[-20, -50], [20, -50], [20, 50], [-20, 50]],
            "centroid" => [60, -30],
            "bbox_mm" => [40, 100],
            "area_mm2" => 4000.0
          }
        ]
      })
    )

    picks = [%{"id" => "t1", "name" => "Chisel", "thickness" => 36, "sides" => "uneven"}]
    assert %{isError: false} = result = call("add_traced", %{"picks" => picks})

    assert %{"sides" => "uneven", "thickness" => 36} =
             Scene.get(Scene.load(project), "chisel").source

    # Its far corner is 113 mm from the point under the lens: 36 mm up, 15.4 mm further out.
    assert text(result) =~
             "An uneven tool's far side stays as traced, so its blade isn't cut, and its pocket is that much loose on the side away from the phone: up to 15.4 mm on chisel (36 mm, uneven)."

    # A block that thick all along loses the parallax of two thirds of it: 113 * 24 / 300 mm.
    assert %{isError: false} =
             result =
             call("set_params", %{"object" => "chisel", "values" => %{"sides" => "straight"}})

    assert text(result) =~
             "Parallax taken off the far side: up to 9.1 mm on chisel (36 mm, straight)."

    assert %{isError: false} =
             result = call("set_params", %{"object" => "chisel", "values" => %{"sides" => nil}})

    assert text(result) =~ ~s(set_params each one's sides to take it out)
    refute Map.has_key?(Scene.get(Scene.load(project), "chisel").source, "sides")

    assert %{isError: true} =
             result =
             call("set_params", %{"object" => "chisel", "values" => %{"sides" => "tapered"}})

    assert text(result) =~ ~s|sides ("straight", "round", "uneven" or null)|
  end

  @tag :openscad
  test "look cuts a hung part in its own frame, along the world axis its axis turned into", %{
    project: project
  } do
    # Turned a quarter about X, as a board hung by its seat: its +Z faces the room (-Y).
    call("add_object", %{
      "id" => "board",
      "role" => "part",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [100, 60, 10]},
      "transform" => %{"translate" => [0, 0, 50], "rotate" => [90, 0, 0]}
    })

    assert %{isError: false} =
             result =
             Tools.call(
               "look",
               %{"section" => %{"axis" => "z", "offset" => 4, "in" => "board"}},
               project.slug
             )

    # Its z <= 4 is world y >= -4.
    assert text(result) =~ "z = 4 in board's frame (world y = -4, keeping world y >= -4)"
  end

  @tag :openscad
  test "look turns a section's views to face the cut face", %{project: project} do
    call("add_object", %{"id" => "holder", "role" => "part", "source" => @box})
    look = &text(Tools.call("look", &1, project.slug))

    # Keeping the front half (y <= 0), whose cut faces the back: from the front the kept
    # side hides the cut, so the view is mirrored; from the right it's edge-on, so the
    # camera swings 30° toward the back.
    front_half = %{"axis" => "y", "offset" => 0, "keep" => "below"}
    said = look.(%{"section" => front_half, "views" => ["front", "right"]})
    assert said =~ "front turned to Back to face the cut, since the kept side hid it from there"

    assert said =~
             "right turned to Az 30, el 0 to face the cut, since it looked along the cut plane"

    # The back half's cut faces the front, so the front view stays.
    said = look.(%{"section" => %{front_half | "keep" => "above"}, "views" => ["front"]})
    refute said =~ "to face the cut"

    # Keeping the top (z >= 40) of the 85 mm box, a view from above sees its lid: it goes
    # below the cut, at the same azimuth.
    top = %{"axis" => "z", "offset" => 40, "keep" => "above"}
    said = look.(%{"section" => top, "azimuth" => -60, "elevation" => 30})
    assert said =~ "Az -60, el 30 turned to Az -60, el -30 to face the cut"
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 10)
  test "check_fit names a carved tool that stands above its part's top", %{project: project} do
    # A 30 mm tall block carving a 20 x 20 x 50 tool that stands on its floor at z = 10.
    call("add_object", %{
      "id" => "battery",
      "role" => "fixture",
      "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 50]},
      "transform" => %{"translate" => [0, 0, 10]}
    })

    call("add_object", %{
      "id" => "holder",
      "role" => "part",
      "source" => %{"type" => "scad"},
      "code" => """
      include <.clay/clay.scad>
      difference() { translate([-30, -30, 0]) cube([60, 60, 30]); clay_negative("battery"); }
      """
    })

    assert %{isError: false} = result = Tools.call("check_fit", %{}, project.slug)
    assert text(result) =~ ~r/battery stands 30(\.0)? mm above the top of holder/

    # Laid lower, it sits inside and nothing is said.
    call("update_object", %{"id" => "battery", "transform" => %{"translate" => [0, 0, 5]}})

    Tools.call(
      "set_params",
      %{"object" => "battery", "values" => %{"size" => [20, 20, 20]}},
      project.slug
    )

    assert %{isError: false} = result = Tools.call("check_fit", %{}, project.slug)
    refute text(result) =~ "stands"
  end

  test "history saves a named version, and says when nothing changed", %{project: project} do
    assert %{isError: false} =
             result = Tools.call("history", %{"save" => "Before the lid"}, "zt_tools")

    assert text(result) =~ ~r/Saved as #\d+ \(Before the lid\)/
    assert [%{"label" => "Before the lid", "source" => "agent"} | _] = Clay.History.list(project)

    assert text(Tools.call("history", %{"save" => "Again"}, "zt_tools")) =~ "Nothing changed"
  end

  test "add_object copies an object, its settings and pin, beside it", %{project: project} do
    call("add_object", %{"id" => "rail", "role" => "context", "source" => @box})

    call("add_object", %{
      "id" => "tape",
      "role" => "fixture",
      "source" => @box,
      "parent" => "rail",
      "clearance" => 0.8
    })

    assert %{isError: false} = call("add_object", %{"id" => "tape_2", "copy" => "tape"})

    assert %{name: "tape copy", parent: "rail", clearance: 0.8, source: @box} =
             copy = Scene.get(Scene.load(project), "tape_2")

    assert copy.transform["translate"] == [20, 0, 0]

    # Fields passed with the copy change it.
    call("add_object", %{
      "id" => "tape_3",
      "copy" => "tape",
      "name" => "Spare",
      "transform" => %{}
    })

    assert %{name: "Spare", parent: "rail"} = Scene.get(Scene.load(project), "tape_3")

    assert text(call("add_object", %{"id" => "x", "copy" => "nope"})) =~ "No object nope"
    assert text(call("add_object", %{"id" => "x"})) =~ "`role` and `source`, or `copy`"
  end

  # A stand-in for an open ProjectLive: it acknowledges, as the page does, and hands the
  # request to the test.
  defp open_page(slug) do
    test = self()
    id = Projects.get!(slug).id

    pid =
      spawn_link(fn ->
        Chat.subscribe(id)
        send(test, :subscribed)

        receive do
          {:show_user, payload, from, ref} ->
            send(from, {:shown, ref})
            send(test, {:payload, payload})
        end
      end)

    assert_receive :subscribed
    pid
  end

  test "plugin_describe print_extras lists the filament catalog Colors names colours from" do
    fixtures = Application.fetch_env!(:clay, :plugins_dir)
    plugins = Path.join(Application.fetch_env!(:clay, :workspace), "plugins")
    File.mkdir_p!(plugins)
    File.ln_s!(Path.expand("plugins/print_extras"), Path.join(plugins, "print_extras"))
    Application.put_env(:clay, :plugins_dir, plugins)
    Clay.Plugins.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, fixtures)
      Clay.Plugins.reload()
    end)

    lines = text(Tools.call("plugin_describe", %{"plugin" => "print_extras"}, "zt_tools"))

    for l <- Clay.Filaments.lines(), c <- l["colors"] do
      assert lines =~ "#{l["line"]}, material #{l["material"]}: "
      assert lines =~ "#{c["name"]} #{c["color"]}"
    end
  end

  test "show_user sends the user's view the camera, a section and a selection" do
    call("add_object", %{"id" => "tape", "role" => "fixture", "source" => @box})
    open_page("zt_tools")

    result =
      Tools.call(
        "show_user",
        %{
          "view" => "front",
          "distance" => 300,
          "select" => "tape",
          "section" => %{"axis" => "x", "offset" => 5, "keep" => "above"},
          "tab" => "objects"
        },
        "zt_tools"
      )

    assert %{isError: false} = result

    assert text(result) =~
             "Shown on the user's screen: camera azimuth -90°, elevation 0°, 300 mm away; selected tape"

    assert_receive {:payload, payload}

    assert payload == %{
             "camera" => %{"azimuth" => -90, "elevation" => 0, "distance" => 300},
             "select" => "tape",
             "section" => %{"axis" => "x", "offset" => 5, "keep" => "above"},
             "tab" => "objects"
           }
  end

  test "show_user refuses unknown objects, and says when nobody is looking" do
    assert text(Tools.call("show_user", %{"select" => "ghost"}, "zt_tools")) =~ "No object ghost"
    assert text(Tools.call("show_user", %{}, "zt_tools")) =~ "Nothing to show"

    assert text(Tools.call("show_user", %{"step" => 1}, "zt_tools")) =~
             "only there for an assembly"

    assert %{isError: true} = result = Tools.call("show_user", %{"explode" => 0.4}, "zt_tools")
    assert text(result) =~ "Nobody has"
  end

  test "show_user opens the Texture panel on a part with the agent's settings, or closes it" do
    call("add_object", %{"id" => "lid", "role" => "part", "source" => @box})
    call("add_object", %{"id" => "tape", "role" => "fixture", "source" => @box})
    open_page("zt_tools")
    preset = %{"pattern" => "hex", "region" => %{"include" => [%{"side" => "sides"}]}}

    result =
      Tools.call(
        "show_user",
        %{"texture" => %{"object" => "lid", "params" => preset}},
        "zt_tools"
      )

    assert text(result) =~ "the Texture panel open on lid with hex"
    assert_receive {:payload, %{"texture" => %{"object" => "lid", "params" => ^preset}}}

    assert text(Tools.call("show_user", %{"texture" => %{"object" => "tape"}}, "zt_tools")) =~
             "texture.object must be a part. Parts: main, lid"

    assert text(
             Tools.call(
               "show_user",
               %{"texture" => %{"object" => "lid", "params" => %{"depth" => 12}}},
               "zt_tools"
             )
           ) =~ "texture.params: params.depth: 12 is above the maximum 3"

    open_page("zt_tools")

    assert text(Tools.call("show_user", %{"texture" => false}, "zt_tools")) =~
             "Texture panel closed"

    assert_receive {:payload, %{"texture" => false}}
  end
end
