defmodule Clay.Export.SeamsPrintabilityTest do
  # Printability sweeps the configured workspace under the global replay retention lock.
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :print

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Scene.Object

  @tag :openscad
  @tag spec: "clay.print_export.printability_results"
  test "the real printability pipeline returns the saved seam plan with its geometry check" do
    dir =
      Path.join(System.tmp_dir!(), "clay-seam-printability-#{System.unique_integer([:positive])}")

    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, dir)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    File.write!(Path.join(dir, "box.scad"), "cube([20, 15, 10]);\n")
    project = %Project{slug: "zt_seam_check", dir: dir, title: "Seam check", main: "box.scad"}

    part =
      Object.from_map(%{
        "id" => "box",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "box.scad"},
        "print" => %{
          "extras" => %{
            "print_extras" => %{
              "seam" => %{"position" => "aligned", "note" => "Rear corner hidden by the wall."}
            }
          }
        }
      })

    assert :ok = Scene.save(project, %Scene{objects: [part]})
    assert {:ok, _} = Assembly.render(project, views: false)
    assert {:ok, result} = Assembly.printability(project, "box")
    assert result["summary"] =~ "Rear corner hidden by the wall"
    assert result["seam"] =~ "expected aligned seams"
    assert is_list(result["issues"])
    assert File.regular?(result["image"])
    assert {:ok, saved} = Assembly.printability_results(project)["box"]
    assert Map.drop(saved, ["image"]) == Map.drop(result, ["image"])
    assert File.read!(saved["image"]) == File.read!(result["image"])

    moved = dir <> "-moved"
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(moved) end)
    File.rename!(dir, moved)
    project = %{project | dir: moved}
    assert {:ok, saved} = Assembly.printability_results(project)["box"]
    assert saved["summary"] == result["summary"]
    assert saved["image"] == Path.join(moved, ".clay/out/printability/box/printability.png")
    assert File.regular?(saved["image"])
  end
end
