defmodule Clay.Plugins.SafePathsTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry
  @moduletag :integration

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Plugins.{Check, Inputs, Runs}
  alias Clay.Scene.Object

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "project")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(Path.join(dir, ".clay/out/objects"))
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.json"), ~s({"object":"part","stl_sha256":"sha"}))
    p = %Project{slug: "paths", dir: dir}
    run = Runs.create(p, "paths")
    scene = %Scene{objects: [%Object{id: "part", role: "part", source: %{}}]}
    %{project: p, outside: outside, run: run, scene: scene}
  end

  for type <- ~w(file image) do
    @tag spec: ["clay.plugins.safe_file_inputs"]
    test "#{type} input validation and copying reject file and directory links", c do
      type = unquote(type)

      manifest = %{
        "id" => "paths",
        "inputs" => [%{"name" => "input", "type" => type, "accept" => [".json"]}]
      }

      File.ln_s!(Path.join(c.outside, "secret.json"), Path.join(c.project.dir, "link.json"))
      File.ln_s!(c.outside, Path.join(c.project.dir, "linked-dir"))

      for path <- ["link.json", "linked-dir/secret.json"] do
        inputs = %{"input" => path}
        assert [_] = Inputs.errors(manifest, inputs, c.scene, c.project)
        assert {:error, message} = Inputs.build(c.project, manifest, inputs, c.scene, %{}, c.run)
        assert message =~ "without symlinks"
        refute File.exists?(Path.join([Runs.dir(c.project, c.run), "in", Path.basename(path)]))
      end
    end
  end

  @tag spec: ["clay.plugins.safe_file_inputs"]
  test "input copying rechecks paths after planning", c do
    path = Path.join(c.project.dir, "input.json")
    File.write!(path, "{}")
    m = %{"id" => "paths", "inputs" => [%{"name" => "input", "type" => "file"}]}
    inputs = %{"input" => "input.json"}
    assert [] = Inputs.errors(m, inputs, c.scene, c.project)
    File.rm!(path)
    File.ln_s!(Path.join(c.outside, "secret.json"), path)

    assert {:error, "input.json must stay inside the project without symlinks"} =
             Inputs.build(c.project, m, inputs, c.scene, %{}, c.run)
  end

  @tag spec: ["clay.plugins.safe_file_inputs"]
  test "ordinary file inputs are copied and hashed", c do
    File.write!(Path.join(c.project.dir, "input.json"), "{}")
    m = %{"inputs" => [%{"name" => "input", "type" => "file"}]}

    assert {:ok, request, record} =
             Inputs.build(c.project, m, %{"input" => "input.json"}, c.scene, %{}, c.run)

    assert File.read!(request["input"]["path"]) == "{}"
    assert record["input"]["sha256"] == Runs.sha256(request["input"]["path"])
  end

  test "object and objects input copies reject linked renders", c do
    rendered = Assembly.stl_path(c.project, "part")
    File.ln_s!(Path.join(c.outside, "secret.json"), rendered)

    for {type, value} <- [{"object", "part"}, {"objects", ["part"]}] do
      m = %{"inputs" => [%{"name" => "input", "type" => type}]}

      assert {:error, message} =
               Inputs.build(c.project, m, %{"input" => value}, c.scene, %{}, c.run)

      assert message =~ "without symlinks"
    end
  end

  test "copy destinations reject linked files and run directories", c do
    File.write!(Path.join(c.project.dir, "input.json"), "{}")
    m = %{"inputs" => [%{"name" => "input", "type" => "file"}]}
    in_dir = Path.join(Runs.dir(c.project, c.run), "in")
    File.ln_s!(Path.join(c.outside, "secret.json"), Path.join(in_dir, "input.json"))

    reason =
      "#{Path.relative_to(Path.join(in_dir, "input.json"), c.project.dir)} must stay inside the project without symlinks"

    assert {:error, ^reason} =
             Inputs.build(c.project, m, %{"input" => "input.json"}, c.scene, %{}, c.run)

    File.rm_rf!(in_dir)
    File.ln_s!(c.outside, in_dir)

    reason =
      "#{Path.relative_to(in_dir, c.project.dir)} must stay inside the project without symlinks"

    assert {:error, ^reason} =
             Inputs.build(c.project, m, %{"input" => "input.json"}, c.scene, %{}, c.run)

    assert File.read!(Path.join(c.outside, "secret.json")) =~ "stl_sha256"
    refute File.exists?(Path.join(c.outside, "input.json"))
  end

  for rule <- ~w(inside near) do
    test "#{rule} regions reject linked renders", c do
      File.ln_s!(Path.join(c.outside, "secret.json"), Assembly.stl_path(c.project, "part"))
      params = %{"region" => %{"include" => [%{unquote(rule) => "part"}]}}
      assert {:error, message} = regions(c, params)
      assert message =~ "without symlinks"
    end

    test "#{rule} regions reject linked cached meshes", c do
      floats =
        for value <- [0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0],
            into: <<>>,
            do: <<value * 1.0::little-float-32>>

      data = [<<0::640>>, <<1::little-32>>, floats, <<0::16>>]
      File.write!(Assembly.stl_path(c.project, "part"), data)
      in_dir = Path.join(Runs.dir(c.project, c.run), "in")
      copy = Path.join(in_dir, "part.region.stl")
      File.write!(copy, data)

      world = Scene.world_matrix(c.scene, "part", %{}, 0.0)
      matrix = Clay.Scene.Math.multiply(Clay.Scene.Math.invert(world), world)
      assert {:ok, cached} = Clay.Hardware.Copies.merged(copy, [matrix])
      File.rm!(cached)
      secret = Path.join(c.outside, "secret.stl")
      File.write!(secret, "outside secret")
      File.ln_s!(secret, cached)

      params = %{"region" => %{"include" => [%{unquote(rule) => "part"}]}}
      assert {:error, message} = regions(c, params)
      assert message =~ "without symlinks"
      assert File.lstat!(cached).type == :symlink
      assert {:error, :enoent} = File.lstat(Path.join(in_dir, "part__in_part.stl"))
      assert File.read!(secret) == "outside secret"
    end
  end

  test "selection regions reject linked files and directories", c do
    dir = Project.path(c.project, "selections")
    File.mkdir_p!(dir)
    File.ln_s!(Path.join(c.outside, "secret.json"), Path.join(dir, "sel.json"))
    params = %{"region" => %{"exclude" => [%{"selection" => "sel"}]}}

    assert {:error, "There is no selection sel: select the surface in the viewer and send it."} =
             regions(c, params)

    File.rm_rf!(dir)
    File.ln_s!(c.outside, dir)
    params = %{"region" => %{"include" => [%{"selection" => "secret"}]}}

    assert {:error, "There is no selection secret: select the surface in the viewer and send it."} =
             regions(c, params)
  end

  for type <- ~w(mesh scad image) do
    test "#{type} outputs reject external, internal and dangling links", c do
      dir = Path.join(Runs.dir(c.project, c.run), "out")
      File.write!(Path.join(dir, "regular.json"), "{}")

      for {target, file} <- [
            {Path.join(c.outside, "secret.json"), "external.json"},
            {Path.join(dir, "regular.json"), "internal.json"},
            {Path.join(c.outside, "missing"), "dangling.json"}
          ] do
        File.ln_s!(target, Path.join(dir, file))
        assert {:error, message} = output(c, dir, unquote(type), file)
        assert message =~ "isn't in out_dir"
        assert message =~ "Nothing changed."
      end
    end
  end

  test "output checks reject a linked output directory and linked run ancestor", c do
    dir = Path.join(Runs.dir(c.project, c.run), "out")
    File.rm_rf!(dir)
    File.ln_s!(c.outside, dir)

    assert {:error, "paths's output was rejected: secret.json isn't in out_dir. Nothing changed."} =
             output(c, dir, "image", "secret.json")

    File.rm!(dir)
    run_dir = Runs.dir(c.project, c.run)
    File.mkdir_p!(Path.join(c.outside, "out"))
    File.write!(Path.join(c.outside, "out/secret.json"), "{}")
    File.rm_rf!(run_dir)
    File.ln_s!(c.outside, run_dir)

    assert {:error, "paths's output was rejected: secret.json isn't in out_dir. Nothing changed."} =
             output(c, dir, "image", "secret.json")
  end

  test "regular output files pass the gate", c do
    dir = Path.join(Runs.dir(c.project, c.run), "out")
    File.write!(Path.join(dir, "regular.json"), "{}")
    assert {:ok, %{}, []} = output(c, dir, "image", "regular.json")
  end

  defp output(c, dir, type, file) do
    m = %{
      "id" => "paths",
      "kind" => "generate",
      "outputs" => [%{"name" => "out", "type" => type}]
    }

    result = %{
      "summary" => "Output",
      "outputs" => [%{"name" => "out", "type" => type, "file" => file}]
    }

    Check.check(m, result, dir, nil, project: c.project)
  end

  defp regions(c, params) do
    m = %{
      "inputs" => [%{"name" => "input", "type" => "object"}],
      "params" => %{"properties" => %{"region" => %{"x-clay" => "region"}}}
    }

    Inputs.resolve_regions(
      c.project,
      m,
      params,
      %{"input" => %{"id" => "part", "sha256" => "sha"}},
      c.scene,
      %{},
      c.run
    )
  end
end
