defmodule Clay.Plugins.InputsTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, Projects, Scene}
  alias Clay.Plugins.{Inputs, Runs}
  alias Clay.Scene.{Math, Object}

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    project = %Project{slug: "zt_cut_inputs", dir: Path.join(directory, "project")}
    File.mkdir_p!(Project.path(project, "selections"))
    File.mkdir_p!(Path.dirname(Assembly.stl_path(project, "part")))

    scene = %Scene{
      objects: [
        %Object{id: "part", role: "part", transform: %{"translate" => [10, 0, 0]}},
        %Object{id: "other", role: "reference", transform: %{"translate" => [14, 0, 0]}}
      ]
    }

    vertices = [[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0, 1]]

    triangles =
      for indices <- [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]] do
        values = [0, 0, 0] ++ Enum.flat_map(indices, &Enum.at(vertices, &1))
        [for(n <- values, into: <<>>, do: <<n * 1.0::little-float-32>>), <<0::16>>]
      end

    for id <- ~w(part other),
        do: File.write!(Assembly.stl_path(project, id), [<<0::640>>, <<4::little-32>>, triangles])

    File.write!(Path.join(project.dir, "settings.json"), "{\"actual\": true}\n")

    manifest = %{
      "id" => "capture",
      "inputs" => [
        %{"name" => "object", "type" => "object"},
        %{"name" => "file", "type" => "file"}
      ],
      "params" => %{
        "properties" => %{
          "nested" => %{"items" => %{"properties" => %{"region" => %{"x-clay" => "region"}}}}
        }
      },
      "extras" => %{"schema" => %{"properties" => %{"region" => %{"x-clay" => "region"}}}}
    }

    run = Runs.create(project, "capture")

    {:ok, destination} =
      Projects.safe_path(project, Project.path(project, "cut_candidates/attempts/owned/in"))

    %{project: project, scene: scene, manifest: manifest, run: run, destination: destination}
  end

  test "explicit destinations capture object and file bytes while defaults keep run inputs", c do
    values = %{"object" => "part", "file" => "settings.json"}
    assert {:ok, ordinary, _} = Inputs.build(c.project, c.manifest, values, c.scene, %{}, c.run)
    assert ordinary["object"]["stl"] == Path.join([Runs.dir(c.project, c.run), "in", "part.stl"])

    assert {:ok, captured, _} =
             Inputs.build(c.project, c.manifest, values, c.scene, %{}, c.run, %{},
               in_dir: c.destination
             )

    assert captured["object"]["stl"] == Path.join(c.destination, "part.stl")
    assert captured["file"]["path"] == Path.join(c.destination, "settings.json")
    assert File.read!(captured["object"]["stl"]) == File.read!(ordinary["object"]["stl"])
    assert captured["object"]["sha256"] == ordinary["object"]["sha256"]
    assert File.read!(captured["file"]["path"]) == "{\"actual\": true}\n"
  end

  describe "neighbours" do
    setup c do
      rendered = File.read!(Assembly.stl_path(c.project, "part"))

      for id <- ~w(lid pin hidden made_from_part),
          do: File.write!(Assembly.stl_path(c.project, id), rendered)

      lid = %Object{
        id: "lid",
        role: "part",
        transform: %{"translate" => [10, 0, 5]},
        motion: %{"path" => [%{"translate" => [0, 0, 8]}]}
      }

      around = [
        lid,
        %Object{
          id: "pin",
          role: "hardware",
          source: %{"type" => "hardware", "item" => "dowel_3", "length" => 20},
          transform: %{"translate" => [13, 0, 0]}
        },
        %Object{id: "hidden", role: "part", visible: false},
        %Object{id: "never_rendered", role: "part"},
        %Object{id: "part_src", role: "source"},
        %Object{id: "made_from_part", role: "part", derived: %{"from" => "part"}}
      ]

      scene = %{c.scene | objects: c.scene.objects ++ around}

      manifest =
        Map.put(c.manifest, "inputs", [
          %{"name" => "object", "type" => "object", "neighbours" => true}
        ])

      %{scene: scene, manifest: manifest}
    end

    test "a slot that asks gets the assembly around it, each pose in the object's frame", c do
      assert {:ok, %{"object" => object}, _} =
               Inputs.build(c.project, c.manifest, %{"object" => "part"}, c.scene, %{}, c.run)

      assert Enum.map(object["neighbours"], & &1["id"]) == ~w(lid pin)
      [lid, pin] = object["neighbours"]

      assert File.read!(lid["stl"]) == File.read!(Assembly.stl_path(c.project, "lid"))
      assert Path.dirname(lid["stl"]) == Path.dirname(object["stl"])

      # The lid sits 5 mm up and lifts 8 more, relative to the part at x = 10.
      assert translation(hd(lid["poses"])) == [0.0, 0.0, 5.0]
      assert translation(List.last(lid["poses"])) == [0.0, 0.0, 13.0]
      assert length(lid["poses"]) > 2

      # A part that doesn't move has one pose, however finely the motion is sampled.
      assert [pose] = pin["poses"]
      assert translation(pose) == [3.0, 0.0, 0.0]

      assert Enum.sort_by(object["neighbours_left_out"], & &1["id"]) == [
               %{"id" => "hidden", "why" => "hidden"},
               %{"id" => "never_rendered", "why" => "not rendered"}
             ]
    end

    test "a neighbour with an empty STL is left out, not handed to the plugin", c do
      File.write!(Assembly.stl_path(c.project, "lid"), [<<0::640>>, <<0::little-32>>])

      assert {:ok, %{"object" => object}, _} =
               Inputs.build(c.project, c.manifest, %{"object" => "part"}, c.scene, %{}, c.run)

      assert Enum.map(object["neighbours"], & &1["id"]) == ~w(pin)
      assert %{"id" => "lid", "why" => "failed"} in object["neighbours_left_out"]
      refute File.exists?(Path.join(Path.dirname(object["stl"]), "neighbour-lid.stl"))
    end

    test "a failed render keeps its last good STL, and says so", c do
      assert {:ok, %{"object" => object}, _} =
               Inputs.build(
                 c.project,
                 c.manifest,
                 %{"object" => "part"},
                 c.scene,
                 %{},
                 c.run,
                 %{},
                 failed: %{"lid" => "syntax error", "never_rendered" => "syntax error"}
               )

      assert Enum.map(object["neighbours"], & &1["id"]) == ~w(lid pin)
      assert %{"id" => "lid", "why" => "failed"} in object["neighbours_left_out"]
      assert %{"id" => "never_rendered", "why" => "failed"} in object["neighbours_left_out"]
    end

    test "a turned part sees its neighbour in its own frame", c do
      [near] =
        neighbours(c, [
          %Object{
            id: "part",
            role: "part",
            transform: %{"translate" => [10, 0, 0], "rotate" => [0, 0, 90]}
          },
          %Object{id: "near", role: "part", transform: %{"translate" => [10, 5, 0]}}
        ])

      assert [pose] = near["poses"]
      assert translation(pose) == [5.0, 0.0, 0.0]
    end

    test "a part that moves past a still neighbour gets every relative pose", c do
      [near] =
        neighbours(c, [
          %Object{id: "part", role: "part", motion: %{"path" => [%{"translate" => [0, 0, 4]}]}},
          %Object{id: "near", role: "part", transform: %{"translate" => [3, 0, 0]}}
        ])

      assert translation(hd(near["poses"])) == [3.0, 0.0, 0.0]
      assert translation(List.last(near["poses"])) == [3.0, 0.0, -4.0]
    end

    test "every copy of a part on a glob anchor is a pose", c do
      anchors = %{
        "near" => %{
          "screw_1" => Math.from_transform(%{"translate" => [1, 0, 0]}),
          "screw_2" => Math.from_transform(%{"translate" => [2, 0, 0]})
        }
      }

      [_near, nut] =
        neighbours(
          c,
          [
            %Object{id: "part", role: "part"},
            %Object{id: "near", role: "fixture"},
            %Object{id: "nut", role: "hardware", parent: "near", anchor: "screw_*"}
          ],
          anchors
        )

      assert length(nut["poses"]) == 2
    end

    defp neighbours(c, objects, anchors \\ %{}) do
      for %{id: id} <- objects, id != "part" do
        File.cp!(Assembly.stl_path(c.project, "part"), Assembly.stl_path(c.project, id))
      end

      {:ok, %{"object" => object}, _} =
        Inputs.build(
          c.project,
          c.manifest,
          %{"object" => "part"},
          %Scene{objects: objects},
          anchors,
          c.run
        )

      object["neighbours"]
    end

    test "a slot that doesn't ask gets none", c do
      manifest = Map.put(c.manifest, "inputs", [%{"name" => "object", "type" => "object"}])

      assert {:ok, %{"object" => object}, _} =
               Inputs.build(c.project, manifest, %{"object" => "part"}, c.scene, %{}, c.run)

      refute Map.has_key?(object, "neighbours")
    end

    defp translation(matrix), do: [Enum.at(matrix, 3), Enum.at(matrix, 7), Enum.at(matrix, 11)]
  end

  test "nested placed regions and validated selection bytes belong to the owned input destination",
       c do
    assert {:ok, inputs, _} =
             Inputs.build(c.project, c.manifest, %{"object" => "part"}, c.scene, %{}, c.run, %{},
               in_dir: c.destination
             )

    body =
      "{\n \"object\":\"part\", \"stl_sha256\":\"#{inputs["object"]["sha256"]}\", \"triangles\":[0]\n}\n"

    selection = Project.path(c.project, "selections/picked.json")
    File.write!(selection, body)

    params = %{
      "nested" => [
        %{
          "region" => %{
            "include" => [
              %{"near" => "other"},
              %{"inside" => "other"},
              %{"selection" => "picked"}
            ]
          }
        }
      ]
    }

    assert {:ok, resolved} =
             Inputs.resolve_regions(c.project, c.manifest, params, inputs, c.scene, %{}, c.run,
               in_dir: c.destination
             )

    [entry] = resolved["nested"]
    [near, inside, picked] = entry["region"]["include"]

    for placed <- [near["near"]["stl"], inside["inside"]["stl"]],
        do: assert(Path.dirname(placed) == c.destination)

    copied = picked["selection"]["file"]
    assert Path.dirname(copied) == c.destination
    assert File.read!(copied) == body
    File.write!(selection, "changed live selection")
    assert File.read!(copied) == body
    assert Clay.Assembly.Stl.stats(near["near"]["stl"]).bbox.min == [4.0, 0.0, 0.0]
    placement = Jason.decode!(File.read!(Path.join(c.destination, "region-other__in_part.json")))
    assert Enum.at(placement["matrix"], 3) == 4.0
    assert placement["sha256"] == Runs.sha256(inside["inside"]["stl"])
  end

  test "saved regions also resolve into the explicit destination", c do
    assert {:ok, inputs, _} =
             Inputs.build(c.project, c.manifest, %{"object" => "part"}, c.scene, %{}, c.run, %{},
               in_dir: c.destination
             )

    extras = %{
      "capture" => %{
        "mesh_sha256" => "previous-render",
        "region" => %{"include" => [%{"inside" => "other"}]}
      }
    }

    inputs = put_in(inputs, ["object", "print"], %{"extras" => extras})

    assert {:ok, resolved} =
             Inputs.resolve_saved_regions(c.project, c.manifest, %{}, inputs, c.scene, %{}, c.run,
               in_dir: c.destination
             )

    [rule] = get_in(resolved, ["object", "print", "extras", "capture", "region", "include"])
    assert Path.dirname(rule["inside"]["stl"]) == c.destination
  end

  test "a refused path inside the project is named from the project, not the disk", c do
    rendered = Assembly.stl_path(c.project, "part")
    real = rendered <> ".real"
    File.rename!(rendered, real)
    File.ln_s!(real, rendered)

    assert {:error, message} =
             Inputs.build(c.project, c.manifest, %{"object" => "part"}, c.scene, %{}, c.run)

    assert message =~ "must stay inside the project"
    refute message =~ c.project.dir
  end

  test "explicit input destinations refuse outside-project paths and symlinks", c do
    outside = Path.join(Path.dirname(c.project.dir), "outside")
    File.mkdir_p!(outside)
    link = Project.path(c.project, "linked-inputs")
    File.ln_s!(outside, link)

    for {destination, named} <- [{outside, outside}, {link, ".clay/linked-inputs"}] do
      reason = "#{named} must stay inside the project without symlinks"

      assert {:error, ^reason} =
               Inputs.build(
                 c.project,
                 c.manifest,
                 %{"object" => "part"},
                 c.scene,
                 %{},
                 c.run,
                 %{},
                 in_dir: destination
               )

      assert {:error, ^reason} =
               Inputs.resolve_regions(c.project, c.manifest, %{}, %{}, c.scene, %{}, c.run,
                 in_dir: destination
               )
    end

    assert File.ls!(outside) == []
  end

  test "an exhausted capture deadline refuses before changing an existing owned input", c do
    File.mkdir_p!(c.destination)
    target = Path.join(c.destination, "part.stl")
    File.write!(target, "previous owned input")

    assert {:error, message} =
             Inputs.build(c.project, c.manifest, %{"object" => "part"}, c.scene, %{}, c.run, %{},
               in_dir: c.destination,
               deadline: System.monotonic_time(:millisecond) - 1
             )

    assert message =~ "deadline"
    assert File.read!(target) == "previous owned input"
  end
end
