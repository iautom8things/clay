defmodule Clay.ServiceLogTimerTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  @moduletag :tmp_dir
  @tag spec: "clay.local_service.rotation"
  @tag capture_log: true
  test "automatic checks continue after an inaccessible archive", %{tmp_dir: tmp} do
    default = start_supervised!(Clay.ServiceLog.child_spec(path: Path.join(tmp, "default.log")))
    assert :sys.get_state(default).interval == to_timeout(minute: 1)
    directory = Path.join(tmp, "read-only")
    File.mkdir_p!(directory)
    log = Path.join(directory, "clay.log")
    File.write!(log, "keep this log")
    File.chmod!(directory, 0o500)
    on_exit(fn -> File.chmod!(directory, 0o700) end)

    rotator =
      start_supervised!(
        Supervisor.child_spec(
          {Clay.ServiceLog, path: log, max_bytes: 1, interval: 50},
          id: :automatic_rotation
        )
      )

    _ = :sys.get_state(rotator)
    assert File.read!(log) == "keep this log"
    File.chmod!(directory, 0o700)
    :erlang.trace(rotator, true, [:receive])
    assert_receive {:trace, ^rotator, :receive, :rotate}, 2_000
    assert_receive {:trace, ^rotator, :receive, :rotate}, 2_000
    _ = :sys.get_state(rotator)
    assert File.read!(log) == ""
    assert File.read!(log <> ".1") == "keep this log"
  end
end
