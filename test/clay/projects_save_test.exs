defmodule Clay.ProjectsSaveTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :storage

  alias Clay.{Project, Projects}

  @moduletag :tmp_dir

  @tag spec: ["clay.projects.complete_metadata_replacement"]
  test "readers keep complete metadata while an update publishes its replacement", %{tmp_dir: tmp} do
    previous = Application.fetch_env(:clay, :workspace)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env(workspace: previous) end)
    Application.put_env(:clay, :workspace, tmp)
    {:ok, project} = Projects.create("Before the update")
    path = Project.path(project, "project.json")
    before = File.read!(path)
    {:ok, reader} = File.open(path, [:read, :binary])

    try do
      Projects.update(project, title: "After the update")

      assert IO.binread(reader, :eof) == before
      assert Jason.decode!(File.read!(path))["title"] == "After the update"
      assert Projects.get!(project.id).title == "After the update"
      assert Path.wildcard(path <> ".*.tmp") == []
    after
      File.close(reader)
    end
  end
end
