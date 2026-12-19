defmodule Clay.SeamPathsExportTest do
  # shared: application config plugins_dir is global
  use Clay.DataCase, async: false
  @moduletag area: :print

  alias Clay.{Assembly, Export, Project, Projects, Scene}
  alias Clay.Plugins.{Registry, Runs}
  alias Clay.Scene.Object

  @moduletag :openscad
  @moduletag :tmp_dir
  @moduletag timeout: to_timeout(minute: 2)

  setup_all do
    previous = Application.fetch_env!(:clay, :plugins_dir)
    Application.put_env(:clay, :plugins_dir, Path.expand("../../plugins", __DIR__))

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, previous)
      Registry.reload()
    end)

    assert Registry.reload().plugins["print_extras"]
    :ok
  end

  setup %{tmp_dir: dir} do
    Clay.ExportFixtures.configure_bambu(dir)

    project = %Project{
      slug: "zt_seam_paths",
      dir: Path.join(dir, "own"),
      main: "ball.scad",
      title: "Seam paths"
    }

    File.mkdir_p!(Project.clay_dir(project))
    File.write!(Path.join(project.dir, "ball.scad"), "cube([10, 10, 10], center=true);\n")

    part =
      Object.from_map(%{
        "id" => "ball",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "ball.scad"},
        "print" => %{"rotate" => [0, 0, 0]}
      })

    assert :ok = Scene.save(project, %Scene{objects: [part]})
    assert {:ok, _} = Assembly.render(project, views: false)
    stl = Assembly.stl_path(project, "ball")
    foreign = Path.join(dir, "foreign")
    File.mkdir_p!(foreign)
    archive = Path.join(foreign, "faces.npz")
    python = Path.join(Application.fetch_env!(:clay, :py_project), ".venv/bin/python")

    script = """
    import sys, numpy as np, trimesh
    mesh = trimesh.load(sys.argv[1], force='mesh', process=False)
    indices = np.flatnonzero(mesh.face_normals[:, 2] > 0.9)
    np.savez_compressed(sys.argv[2], seam_enforce=indices, seam_avoid=indices,
                        seam_enforce_c=mesh.triangles_center[indices],
                        seam_avoid_c=mesh.triangles_center[indices])
    """

    assert {_, 0} = System.cmd(python, ["-c", script, stl, archive], stderr_to_stdout: true)
    %{project: project, archive: archive, foreign: foreign, sha: Runs.sha256(stl)}
  end

  test "public export rejects linked seam files and parent directories admitted by the schema",
       c do
    File.ln_s!(c.archive, Path.join(c.project.dir, "linked.npz"))
    File.ln_s!(c.foreign, Path.join(c.project.dir, "linked-dir"))

    for kind <- ~w(enforce avoid), path <- ["linked.npz", "linked-dir/faces.npz"] do
      put_seam(c, kind, path)
      assert :ok = Scene.validate(Scene.load(c.project))
      assert :error = Projects.safe_path(c.project, path)
      assert {:error, message} = Export.run(c.project, printer: "x1c", slice: false)
      assert message =~ "seam.#{kind}.faces"
      assert message =~ "without symlinks"
      refute File.exists?(Export.file(c.project))
    end
  end

  test "ordinary archives export, then a link substituted after admission stops the next export",
       c do
    path = Path.join(c.project.dir, "faces.npz")
    File.cp!(c.archive, path)
    put_seam(c, "enforce", "faces.npz")
    assert {:ok, report} = Export.run(c.project, printer: "x1c", slice: false)
    assert [%{"enforced_faces" => 2, "position" => "aligned"}] = report["seams"]
    previous_export = File.read!(Export.file(c.project))
    File.rm!(path)
    File.ln_s!(c.archive, path)
    assert {:error, message} = Export.run(c.project, printer: "x1c", slice: false)
    assert message =~ "without symlinks"
    assert File.read!(Export.file(c.project)) == previous_export
  end

  defp put_seam(c, kind, path) do
    ref = %{
      "region" => %{"include" => [%{"side" => "top"}]},
      "faces" => path,
      "key" => "seam_#{kind}",
      "count" => 2,
      "area_mm2" => 100
    }

    entry = %{
      "mesh_sha256" => c.sha,
      "seam" => %{
        "position" => "aligned",
        "note" => "Rear edge hidden by the stand.",
        kind => ref
      }
    }

    assert {:ok, _} =
             Scene.update_object(c.project, "ball", %{
               "print" => %{"rotate" => [0, 0, 0], "extras" => %{"print_extras" => entry}}
             })
  end
end
