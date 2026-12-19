defmodule Clay.ProcessFixture do
  @moduledoc false

  import ExUnit.Assertions

  def python, do: System.find_executable("python3")
  def args(mode), do: [Path.expand("process/fixture.py", __DIR__), mode]

  def assert_stopped(pids) do
    code = """
    import os, sys, time
    pids = [int(pid) for pid in sys.argv[1:]]
    deadline = time.monotonic() + 2
    while pids and time.monotonic() < deadline:
        remaining = []
        for pid in pids:
            try:
                os.kill(pid, 0)
                remaining.append(pid)
            except ProcessLookupError:
                pass
        pids = remaining
        if pids:
            time.sleep(0.01)
    print(pids)
    sys.exit(bool(pids))
    """

    {output, status} = System.cmd(python(), ["-c", code | Enum.map(pids, &to_string/1)])
    assert status == 0, "surviving OS processes: #{output}"
  end
end
