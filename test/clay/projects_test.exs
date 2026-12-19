defmodule Clay.ProjectsTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  alias Clay.Projects

  @tag spec: "clay.drafting_sheets.new_designs_only"
  test "the starter exception follows the main file after the namer changes its title" do
    dir = Path.join(System.tmp_dir!(), "clay-starter-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    project = %Clay.Project{slug: "p", dir: dir, title: "P", main: "main.scad"}
    starter = Projects.starter_scad(project.title)
    File.write!(Path.join(dir, project.main), starter)
    File.write!(Path.join(dir, "copy.scad"), starter)

    assert Projects.placeholder?(project, project.main)
    refute Projects.placeholder?(project, "copy.scad")
    assert Projects.placeholder?(%{project | title: "Another project"}, project.main)

    File.write!(Path.join(dir, project.main), starter <> "\n// changed\n")
    refute Projects.placeholder?(project, project.main)
  end
end
