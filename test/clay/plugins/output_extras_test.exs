defmodule Clay.Plugins.OutputExtrasTest do
  # Output extras (docs/PLUGINS.md 3.4) and place "new" (4.5.1), on a real
  # project with the grow fixture plugin.
  use Clay.DataCase, async: true
  @moduletag area: :geometry
  import Clay.PluginFixtures, only: [run_plugin: 2]

  alias Clay.{History, Plugins, Project, Scene}

  @moduletag :openscad
  @moduletag timeout: to_timeout(minute: 5)

  @fuzzy %{"settings" => %{"fuzzy_skin" => "external"}}

  setup do
    unique = "#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-extras-test-#{unique}")
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "knob.scad"), "cube([20, 20, 10]);\n")

    scene = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "knob",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "knob.scad"},
          "print" => %{"extras" => %{"print_extras" => @fuzzy}}
        }
      ]
    }

    File.write!(Path.join(dir, ".clay/scene.json"), Jason.encode!(scene))

    on_exit(fn ->
      History.settle()
      File.rm_rf(dir)
    end)

    %{project: %Project{slug: "zt_extras_#{unique}", dir: dir, title: "Knob", main: "knob.scad"}}
  end

  test "a transform with nothing to do returns no output, and nothing changes", %{project: p} do
    before = File.read!(Scene.path(p))
    args = %{"plugin" => "grow", "inputs" => %{"object" => "knob"}, "params" => %{"factor" => 1}}
    assert {:ok, run} = run_plugin(p, args)

    assert Plugins.Text.run(run) =~ "grow 1.0.0 ran; nothing changed."
    assert run["revision"] == nil
    assert File.read!(Scene.path(p)) == before
  end

  test ~s(place "new" keeps the input and adds the output as a mesh beside it), %{project: p} do
    args = %{"plugin" => "grow", "inputs" => %{"object" => "knob"}, "place" => "new"}
    assert {:ok, run} = run_plugin(p, args)

    scene = Scene.load(p)
    new = Scene.get(scene, "knob_grow")

    assert run["placed"]["added"] == ["knob_grow"]
    assert Scene.get(scene, "knob").source["type"] == "scad"

    assert new.source == %{
             "type" => "mesh",
             "file" => ".clay/plugins/runs/#{run["id"]}/out/knob.stl"
           }

    assert %{parent: "knob", role: "part", derived: nil} = new
  end

  @tag spec: "clay.plugins.split_and_color_parity"
  test "split output extras replace paint on piece 1, copy onto piece 2, and restore on revert",
       %{
         project: p
       } do
    alias Clay.Plugins.Place

    orig_pe = %{
      "settings" => %{"wall_loops" => "4"},
      "paint" => [%{"color" => "#dc2626", "material" => "pla", "count" => 10}],
      "filaments" => [%{"color" => "#dc2626", "material" => "pla"}],
      "view" => %{"file" => "orig.paint.bin", "colors" => ["#dc2626"]},
      "mesh_sha256" => String.duplicate("a", 64),
      "triangles" => 24
    }

    scene = Scene.load(p)

    :ok =
      Scene.save(p, %{
        scene
        | objects:
            Enum.map(scene.objects, fn o ->
              %{o | print: %{"material" => "pla", "extras" => %{"print_extras" => orig_pe}}}
            end)
      })

    manifest = %{"id" => "curve_split", "title" => "Curve split", "kind" => "split"}

    result = %{
      "outputs" => [
        %{
          "name" => "piece",
          "type" => "mesh",
          "file" => "piece_1.stl",
          "extras" => %{
            "print_extras" => %{
              "replace_paint" => true,
              "paint" => [],
              "filaments" => [],
              "mesh_sha256" => String.duplicate("b", 64),
              "triangles" => 12
            }
          }
        },
        %{
          "name" => "piece",
          "type" => "mesh",
          "file" => "piece_2.stl",
          "id" => "knob_2",
          "extras" => %{
            "print_extras" => %{
              "replace_paint" => true,
              "paint" => [%{"color" => "#dc2626", "material" => "pla", "count" => 10}],
              "filaments" => [%{"color" => "#dc2626", "material" => "pla"}],
              "view" => %{"file" => "knob_2.paint.bin", "colors" => ["#dc2626"]},
              "mesh_sha256" => String.duplicate("c", 64),
              "triangles" => 12
            }
          }
        }
      ]
    }

    ctx = %{run: "run_1", input: %{"id" => "knob"}, mode: "derive", previous: nil, numbers: %{}}
    assert {:ok, placed} = Place.place(p, manifest, result, ctx)

    after_split = Scene.load(p)
    p1 = Scene.get(after_split, "knob")
    p2 = Scene.get(after_split, "knob_2")

    # Piece 1 keeps its non-paint settings, drops stale parent paint, and never stores replace_paint.
    pe1 = get_in(p1.print, ["extras", "print_extras"])
    assert pe1["settings"] == %{"wall_loops" => "4"}
    refute Map.has_key?(pe1, "paint")
    refute Map.has_key?(pe1, "replace_paint")

    # Piece 2 inherits the transferred paint cleanly without replace_paint.
    pe2 = get_in(p2.print, ["extras", "print_extras"])
    assert [%{"color" => "#dc2626", "count" => 10}] = pe2["paint"]
    assert pe2["filaments"] == [%{"color" => "#dc2626", "material" => "pla"}]
    refute Map.has_key?(pe2, "replace_paint")

    # Revert restores piece 1's exact pre-split paint and removes piece 2.
    assert {:ok, _} = Place.revert(p, "knob", placed)
    reverted = Scene.load(p)
    assert Scene.get(reverted, "knob_2") == nil
    assert get_in(Scene.get(reverted, "knob").print, ["extras", "print_extras"]) == orig_pe
  end
end
