defmodule Clay.Plugins.SafePathRunTest do
  use Clay.DataCase, async: true
  @moduletag area: :geometry
  @moduletag :integration
  import Clay.PluginFixtures, only: [run_plugin: 2]

  alias Clay.{Plugins, Project, Scene}

  @moduletag :tmp_dir

  @tag spec: ["clay.plugins.rejected_outputs_preserve_scene"]
  test "generated SCAD rejects a dangling destination link without writing outside", %{
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "project")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.mkdir_p!(outside)
    project = %Project{slug: "scad_link_run", dir: dir, title: "Paths"}
    before = Jason.encode!(%{"version" => 1, "objects" => [], "joints" => []})
    File.write!(Scene.path(project), before)
    victim = Path.join(outside, "victim.scad")
    destination = Path.join(dir, "box.scad")
    File.ln_s!(victim, destination)

    assert {:error, message} = run_plugin(project, %{"plugin" => "boxgen_scad", "params" => %{}})
    assert message =~ "output was rejected"
    assert message =~ "without symlinks"
    assert File.read!(Scene.path(project)) == before
    assert File.lstat!(destination).type == :symlink
    assert {:error, :enoent} = File.lstat(victim)
    assert [%{"status" => "rejected"}] = Plugins.runs(project)
  end

  @tag spec: ["clay.plugins.rejected_outputs_preserve_scene"]
  test "real plugin runs reject linked output files and directories before changing the scene", %{
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "project")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.png"), "outside")
    project = %Project{slug: "symlink_run", dir: dir, title: "Paths"}
    before = Jason.encode!(%{"version" => 1, "objects" => [], "joints" => []})
    File.write!(Scene.path(project), before)

    for {target, directory?} <- [{Path.join(outside, "secret.png"), false}, {outside, true}] do
      assert {:error, message} =
               run_plugin(project, %{
                 "plugin" => "symlink_output",
                 "params" => %{"target" => target, "directory" => directory?}
               })

      assert message =~ "output was rejected"
      assert message =~ "Nothing changed."
      assert File.read!(Scene.path(project)) == before
      refute File.exists?(Path.join(dir, "secret.png"))
    end

    assert Enum.all?(Plugins.runs(project), &(&1["status"] == "rejected"))
    assert File.read!(Path.join(outside, "secret.png")) == "outside"
  end
end
