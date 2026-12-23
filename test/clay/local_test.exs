defmodule Clay.LocalTest do
  # shared: application config local, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  @moduletag :tmp_dir

  alias Clay.{Pipeline, Project}

  test "Clay Local models photos without Apple's photogrammetry and refuses USD scans up front",
       %{tmp_dir: tmp} do
    photos = List.duplicate("photo.jpg", 8)

    for {local, kind} <- [{true, "photo to 3D"}, {false, "photogrammetry"}] do
      Clay.Test.Env.put_env(:local, local)
      project = %Project{slug: "photos", dir: Path.join(tmp, "photos-#{local}")}
      assert is_binary(Pipeline.build_reference(project, photos))
      assert [%{kind: ^kind}] = Clay.Jobs.list(Project.key(project))
    end

    Clay.Test.Env.put_env(:local, true)
    project = %Project{slug: "scan", dir: Path.join(tmp, "scan")}

    for scan <- ["scan.usdz", "scan.USD"] do
      assert {:error, "needs Clay running on a Mac"} = Pipeline.build_reference(project, [scan])
    end

    assert Clay.Jobs.list(Project.key(project)) == []
    refute File.exists?(Project.clay_dir(project))
  end
end
