defmodule Clay.ScadDeadlineTest do
  # shared: application config openscad is global
  use Clay.TestCase, async: false
  @moduletag area: :geometry
  @moduletag :integration

  alias Clay.{ProcessFixture, Scad}

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-scad-deadline-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    old = Application.fetch_env!(:clay, :openscad)
    exe = Path.join(dir, "openscad")
    [script, _mode] = ProcessFixture.args("sleep")

    File.write!(
      exe,
      "#!/bin/sh\nexec '#{ProcessFixture.python()}' '#{script}' \"$CLAY_TEST_MODE\" \"$@\"\n"
    )

    File.chmod!(exe, 0o755)
    Application.put_env(:clay, :openscad, exe)

    on_exit(fn ->
      Application.put_env(:clay, :openscad, old)
      File.rm_rf!(dir)
    end)

    file = Path.join(dir, "part.scad")
    File.write!(file, "cube(10);")
    %{dir: dir, scad_file: file}
  end

  test "a sleeping OpenSCAD ends at the deadline", %{dir: dir, scad_file: file} do
    pidfile = Path.join(dir, "pids.json")
    timeout = to_timeout(second: 2)
    started = System.monotonic_time(:millisecond)

    assert {:error, "timed out"} =
             Scad.render_file(file, Path.join(dir, "out.stl"),
               timeout: timeout,
               env: [{"CLAY_TEST_MODE", "sleep"}, {"CLAY_TEST_PIDFILE", pidfile}]
             )

    assert System.monotonic_time(:millisecond) - started < timeout + to_timeout(second: 2)
    %{"parent" => pid} = pidfile |> File.read!() |> Jason.decode!()
    ProcessFixture.assert_stopped([pid])
    assert Path.wildcard(Path.join(dir, "*.tmp.stl")) == []
    refute File.exists?(Path.join(dir, "out.stl"))
  end

  test "echo has the same deadline and cleans up a TERM-resistant descendant", %{
    dir: dir,
    scad_file: file
  } do
    pidfile = Path.join(dir, "pids.json")

    assert {:error, "timed out"} =
             Scad.echo_file(file,
               timeout: 2_000,
               env: [{"CLAY_TEST_MODE", "fork"}, {"CLAY_TEST_PIDFILE", pidfile}]
             )

    %{"parent" => parent, "child" => child} = pidfile |> File.read!() |> Jason.decode!()
    ProcessFixture.assert_stopped([parent, child])
  end

  test "OpenSCAD stdout is bounded", %{scad_file: file} do
    assert {:error, "stdout limit exceeded"} =
             Scad.echo_file(file, max_output: 128_000, env: [{"CLAY_TEST_MODE", "lines"}])
  end
end
