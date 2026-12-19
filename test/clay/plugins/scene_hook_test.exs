defmodule Clay.Plugins.SceneHookTest do
  # The scene's side of plugins (docs/PLUGINS.md 4.5.2): role source, derived,
  # and what removing or re-sourcing a derived object does.
  use Clay.DataCase, async: true
  @moduletag area: :geometry

  alias Clay.{Project, Scene}

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-scene-hook-#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)

    scene = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "base",
          "role" => "part",
          "source" => %{"type" => "mesh", "file" => "base.stl"}
        },
        %{
          "id" => "knob",
          "role" => "part",
          "parent" => "base",
          "source" => %{"type" => "mesh", "file" => ".clay/plugins/runs/r/out/knob.stl"},
          "derived" => %{
            "from" => "knob_src",
            "plugin" => "texture",
            "run" => "r",
            "output" => "mesh"
          }
        },
        %{
          "id" => "knob_2",
          "role" => "part",
          "parent" => "knob",
          "source" => %{"type" => "mesh", "file" => ".clay/plugins/runs/r/out/top.stl"},
          "derived" => %{
            "from" => "knob_src",
            "plugin" => "split",
            "run" => "r",
            "output" => "piece"
          }
        },
        %{
          "id" => "knob_src",
          "role" => "source",
          "parent" => "knob",
          "visible" => false,
          "source" => %{"type" => "scad", "file" => "knob.scad"}
        },
        %{
          "id" => "screw",
          "role" => "hardware",
          "parent" => "knob",
          "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12},
          "holes" => %{"knob" => "clearance", "knob_src" => "clearance"}
        }
      ]
    }

    File.write!(Path.join(dir, ".clay/scene.json"), Jason.encode!(scene))
    %{project: %Project{slug: "zt_hook", dir: dir, title: "Knob", main: nil}}
  end

  test "a valid derived scene loads; holes may name sources", %{project: p} do
    assert {:ok, scene} = Scene.read(p)
    assert Scene.get(scene, "knob_src").role == "source"
    assert Scene.owner(scene, Scene.get(scene, "knob_src")).id == "knob"
    assert Enum.map(Scene.sources_of(scene, "knob"), & &1.id) == ["knob_src"]
  end

  test "derived is checked" do
    scene = %Scene{
      objects: [
        Scene.Object.from_map(%{
          "id" => "a",
          "role" => "part",
          "source" => %{"type" => "mesh", "file" => "a.stl"},
          "derived" => %{"from" => "b", "plugin" => 1, "colour" => "x"}
        }),
        Scene.Object.from_map(%{
          "id" => "b",
          "role" => "part",
          "source" => %{"type" => "mesh", "file" => "b.stl"}
        })
      ]
    }

    assert {:error, msg} = Scene.validate(scene)
    assert msg =~ "a: derived doesn't take colour"
    assert msg =~ ~s(a: derived.from "b" must be an object with role source)
    assert msg =~ "a: derived.plugin and derived.run must be strings"
  end

  test "a source made into something can't be removed alone", %{project: p} do
    assert {:error, msg} = Scene.remove_object(p, "knob_src")
    assert msg =~ ~s(plugin_run {"revert": "knob"})
  end

  test "removing a piece keeps the shared source; removing the last user takes it", %{project: p} do
    assert {:ok, _} = Scene.remove_object(p, "knob_2")
    assert Scene.get(Scene.load(p), "knob_src")

    assert {:ok, _} = Scene.remove_object(p, "knob")
    scene = Scene.load(p)
    refute Scene.get(scene, "knob_src")
    assert Scene.get(scene, "screw").holes == %{}
  end

  test "a new source makes a derived object plain again", %{project: p} do
    assert {:ok, _} = Scene.remove_object(p, "knob_2")

    assert {:ok, knob} =
             Scene.update_object(p, "knob", %{
               "source" => %{"type" => "scad", "file" => "knob.scad"}
             })

    assert knob.derived == nil
    scene = Scene.load(p)
    refute Scene.get(scene, "knob_src")
    assert Scene.get(scene, "screw").holes == %{"knob" => "clearance"}
    refute File.read!(Scene.path(p)) =~ "derived"
  end
end
