defmodule Clay.Runner.SettleTest do
  # The worker's settle at a turn's end, cut short. Its OpenSCAD ignores TERM,
  # so it outlives its port by the second its supervisor waits before KILL.
  # shared: application config openscad is global
  use Clay.TestCase, async: false
  @moduletag area: :runner
  @moduletag :integration

  alias Clay.Runner.Settle

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    openscad = Path.join(tmp, "openscad")

    File.write!(
      openscad,
      "#!/bin/sh\ntrap '' TERM\necho $$ > \"$(dirname \"$0\")/openscad.pid\"\nexec sleep 30\n"
    )

    File.chmod!(openscad, 0o755)
    previous = Application.fetch_env!(:clay, :openscad)
    Application.put_env(:clay, :openscad, openscad)
    on_exit(fn -> Application.put_env(:clay, :openscad, previous) end)

    dir = Path.join(tmp, "project")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "main.scad"), "cube(10);\n")
    %{project: %Clay.Project{slug: "box", dir: dir, title: "Box", main: "main.scad"}}
  end

  test "a settle past its deadline returns only once the OpenSCAD it killed is gone",
       %{tmp_dir: tmp, project: project} do
    assert {:error, :timeout} = Settle.run(project, "Made a 10 mm cube.", to_timeout(second: 1))

    pid = tmp |> Path.join("openscad.pid") |> File.read!() |> String.trim()
    refute match?({_, 0}, System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true))
    refute File.exists?(Clay.Assembly.manifest_path(project))
  end
end
