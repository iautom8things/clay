defmodule Clay.Plugins.SeamRegionsTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Assembly.Stl
  alias Clay.Plugins.{Inputs, Manifest, Runs, Schema}
  alias Clay.Scene.Object

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    project = %Project{slug: "zt_seam_regions", dir: dir}
    File.mkdir_p!(Path.dirname(Assembly.stl_path(project, "part")))
    File.mkdir_p!(Project.path(project, "selections"))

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
        floats = for n <- values, into: <<>>, do: <<n * 1.0::little-float-32>>
        [floats, <<0::16>>]
      end

    stl = [<<0::640>>, <<4::little-32>>, triangles]

    for id <- ~w(part other), do: File.write!(Assembly.stl_path(project, id), stl)
    {:ok, manifest} = Manifest.load(Path.expand("../../../plugins/print_extras", __DIR__))
    run = Runs.create(project, manifest["id"])

    {:ok, inputs, _} =
      Inputs.build(project, manifest, %{"object" => "part"}, scene, %{}, run)

    %{project: project, scene: scene, manifest: manifest, run: run, inputs: inputs}
  end

  test "nested and array regions resolve scene objects in the input frame", c do
    params = %{
      "seam" => %{
        "note" => "Hidden rear line.",
        "avoid" => %{"include" => [%{"near" => "other"}, %{"inside" => "other"}]}
      },
      "paint" => [%{"color" => "#ffffff", "region" => %{"include" => [%{"near" => "other"}]}}]
    }

    assert {:ok, params} = Schema.cast(c.manifest["params"], params)
    assert {:ok, resolved} = resolve(c, params)

    for {kind, index} <- [{"near", 0}, {"inside", 1}] do
      ref = Enum.at(resolved["seam"]["avoid"]["include"], index)[kind]
      assert ref["id"] == "other"
      assert File.regular?(ref["stl"])
      assert Stl.stats(ref["stl"]).bbox.min == [4.0, 0.0, 0.0]
      assert Stl.stats(ref["stl"]).bbox.max == [5.0, 1.0, 1.0]
    end

    ref = hd(hd(resolved["paint"])["region"]["include"])["near"]
    assert ref["id"] == "other"
    assert File.regular?(ref["stl"])
  end

  test "selection resolution checks ownership and a required current hash", c do
    path = Project.path(c.project, "selections/selected.json")
    params = seam_selection("selected")

    for {selection, error} <- [
          {%{"object" => "other", "stl_sha256" => c.inputs["object"]["sha256"]}, "not part"},
          {%{"object" => "part"}, "no STL hash"},
          {%{"object" => "part", "stl_sha256" => ""}, "no STL hash"},
          {%{"object" => "part", "stl_sha256" => "stale"}, "older part"}
        ] do
      File.write!(path, Jason.encode!(selection))
      assert {:error, message} = resolve(c, params)
      assert message =~ error
    end

    File.write!(
      path,
      Jason.encode!(%{
        "object" => "part",
        "stl_sha256" => c.inputs["object"]["sha256"],
        "triangles" => [0]
      })
    )

    assert {:ok, resolved} = resolve(c, params)

    assert hd(resolved["seam"]["enforce"]["include"])["selection"] == %{
             "id" => "selected",
             "file" => path
           }
  end

  test "resolved paths from callers and linked or outside selections are rejected", c do
    outside = Path.join(Path.dirname(c.project.dir), "foreign-selection.json")
    File.write!(outside, Jason.encode!(%{"object" => "other", "triangles" => [0]}))

    for kind <- ~w(selection near inside) do
      params = %{
        "seam" => %{
          "enforce" => %{
            "include" => [%{kind => %{"id" => "foreign", "file" => outside, "stl" => outside}}]
          }
        }
      }

      reason = "params.seam.enforce.include[0].#{kind} must name an object or selection id"
      assert {:error, [^reason]} = Schema.cast(c.manifest["params"], params)
      reason = "region.include[0].#{kind} must name an object or selection id"
      assert {:error, ^reason} = resolve(c, params)
    end

    File.ln_s!(outside, Project.path(c.project, "selections/linked.json"))

    assert {:error, "There is no selection linked: select the surface in the viewer and send it."} =
             resolve(c, seam_selection("linked"))

    assert {:error,
            "There is no selection ../../../../foreign-selection: select the surface in the viewer and send it."} =
             resolve(c, seam_selection("../../../../foreign-selection"))

    reason = "There is no selection #{outside}: select the surface in the viewer and send it."
    assert {:error, ^reason} = resolve(c, seam_selection(outside))
  end

  test "changed geometry re-resolves saved IDs into the current run", c do
    region = %{"include" => [%{"near" => "other"}]}

    entry = %{
      "mesh_sha256" => "old",
      "seam" => %{
        "position" => "aligned",
        "note" => "Rear line.",
        "enforce" => %{"region" => region}
      }
    }

    inputs = put_in(c.inputs, ["object", "print"], %{"extras" => %{"print_extras" => entry}})
    run = Runs.create(c.project, "print_extras")

    assert {:ok, resolved} =
             Inputs.resolve_saved_regions(c.project, c.manifest, %{}, inputs, c.scene, %{}, run)

    ref =
      hd(
        get_in(resolved, [
          "object",
          "print",
          "extras",
          "print_extras",
          "seam",
          "enforce",
          "region",
          "include"
        ])
      )["near"]

    assert ref["id"] == "other"
    assert String.starts_with?(ref["stl"], Runs.dir(c.project, run))
    assert Stl.stats(ref["stl"]).bbox.min == [4.0, 0.0, 0.0]

    assert get_in(inputs, [
             "object",
             "print",
             "extras",
             "print_extras",
             "seam",
             "enforce",
             "region"
           ]) == region
  end

  test "reruns recheck saved selection hashes but allow replacing or clearing stale plans", c do
    File.write!(
      Project.path(c.project, "selections/selected.json"),
      Jason.encode!(%{"object" => "part", "stl_sha256" => "old"})
    )

    entry = %{
      "mesh_sha256" => "old",
      "seam" => %{
        "position" => "aligned",
        "note" => "Rear line.",
        "enforce" => %{"region" => seam_selection("selected")["seam"]["enforce"]}
      }
    }

    inputs = put_in(c.inputs, ["object", "print"], %{"extras" => %{"print_extras" => entry}})

    assert {:error, message} =
             Inputs.resolve_saved_regions(c.project, c.manifest, %{}, inputs, c.scene, %{}, c.run)

    assert message =~ "older part"

    for params <- [
          %{"clear" => true},
          %{"seam" => %{"on" => false}},
          %{"seam" => %{"note" => "New rear line."}}
        ] do
      assert {:ok, ^inputs} =
               Inputs.resolve_saved_regions(
                 c.project,
                 c.manifest,
                 params,
                 inputs,
                 c.scene,
                 %{},
                 c.run
               )
    end
  end

  defp seam_selection(id), do: %{"seam" => %{"enforce" => %{"include" => [%{"selection" => id}]}}}

  defp resolve(c, params),
    do: Inputs.resolve_regions(c.project, c.manifest, params, c.inputs, c.scene, %{}, c.run)
end
