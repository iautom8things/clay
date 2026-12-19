defmodule Clay.ServiceLogTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  @moduletag :tmp_dir

  @tag spec: "clay.local_service.rotation"
  test "the default threshold rotates at startup and retains five archives", %{tmp_dir: tmp} do
    log = Path.join(tmp, "clay.log")
    contents = :binary.copy("x", 10 * 1024 * 1024)
    File.write!(log, contents)
    rotator = start_supervised!(Clay.ServiceLog.child_spec(path: log))
    _ = :sys.get_state(rotator)
    assert File.stat!(log).size == 0
    assert File.stat!(log <> ".1").size == byte_size(contents)

    stop_supervised!(Clay.ServiceLog)
    rotator = start_supervised!(Clay.ServiceLog.child_spec(path: log, max_bytes: 1))

    for _ <- 1..6 do
      File.write!(log, "x")
      send(rotator, :rotate)
      _ = :sys.get_state(rotator)
    end

    assert File.exists?(log <> ".5")
    refute File.exists?(log <> ".6")
  end

  @tag spec: "clay.local_service.rotation"
  @tag capture_log: true
  test "an unwritable archive directory cannot crash the rotator", %{tmp_dir: tmp} do
    directory = Path.join(tmp, "read-only")
    File.mkdir_p!(directory)
    log = Path.join(directory, "clay.log")
    File.write!(log, "keep this log")
    File.chmod!(directory, 0o500)
    on_exit(fn -> File.chmod!(directory, 0o700) end)

    rotator = start_supervised!(Clay.ServiceLog.child_spec(path: log, max_bytes: 1))
    _ = :sys.get_state(rotator)
    assert File.read!(log) == "keep this log"
    send(rotator, :rotate)
    _ = :sys.get_state(rotator)
    assert File.read!(log) == "keep this log"
  end

  @tag spec: "clay.local_service.rotation"
  test "rotation keeps launchd's append descriptor and limits retained archives", %{tmp_dir: tmp} do
    log = Path.join(tmp, "clay.log")
    File.write!(log, "")
    inode = File.stat!(log).inode
    writer = File.open!(log, [:append, :binary])
    on_exit(fn -> File.close(writer) end)

    rotator =
      start_supervised!(
        Clay.ServiceLog.child_spec(
          path: log,
          max_bytes: 4,
          keep: 2,
          interval: to_timeout(hour: 1)
        )
      )

    _ = :sys.get_state(rotator)

    for contents <- ["one\n", "two\n", "tri\n"] do
      IO.binwrite(writer, contents)
      send(rotator, :rotate)
      _ = :sys.get_state(rotator)
      assert File.read!(log) == ""
      assert File.read!(log <> ".1") == contents
      assert File.stat!(log).inode == inode
    end

    assert File.read!(log <> ".2") == "two\n"
    refute File.exists?(log <> ".3")
    IO.binwrite(writer, "new")
    assert File.read!(log) == "new"
    send(rotator, :rotate)
    _ = :sys.get_state(rotator)
    assert File.read!(log) == "new"
    assert File.read!(log <> ".1") == "tri\n"
  end
end
