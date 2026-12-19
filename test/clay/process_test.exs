defmodule Clay.ProcessTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage
  @moduletag :integration

  alias Clay.Process, as: Command
  alias Clay.ProcessFixture, as: Fixture

  test "successful output and exit status survive supervision" do
    assert {"hello\n", 0} = Command.cmd("/bin/sh", ["-c", "echo hello"])
    assert {"bad\n", 7} = Command.cmd("/bin/sh", ["-c", "echo bad >&2; exit 7"])
  end

  # Clay Local's HOME is a folder a turn's agent can write; PYTHONUSERBASE moves the
  # user site the same way here, where a version manager's python3 shim needs HOME.
  @tag :tmp_dir
  test "the supervisor loads nothing from the user site", %{tmp_dir: base} do
    env = [{"PYTHONUSERBASE", base}, {"PYTHONNOUSERSITE", nil}]
    code = "import site; print(site.getusersitepackages())"
    {site, 0} = System.cmd(Fixture.python(), ["-c", code], env: env)
    site = String.trim(site)
    marker = Path.join(base, "ran")
    File.mkdir_p!(site)
    File.write!(Path.join(site, "zz.pth"), "import os; open(#{inspect(marker)}, 'w').close()\n")

    # The plant is live: a plain python3 runs it at startup.
    {_, 0} = System.cmd(Fixture.python(), ["-c", "pass"], env: env)
    assert File.exists?(marker)
    File.rm!(marker)

    assert {"", 0} = Command.cmd("/bin/sh", ["-c", "true"], env: env)
    refute File.exists?(marker)
  end

  test "bounded multi-megabyte output is preserved in full" do
    code = "import sys; sys.stdout.write('x' * 2097152)"
    {output, status} = Command.cmd(Fixture.python(), ["-c", code])
    assert status == 0
    assert output == String.duplicate("x", 2 * 1024 * 1024)
  end

  @tag spec: "clay.agent_runtime.codex_turn"
  test "controlled stdin EOF flushes input and preserves the child's final output and successful exit" do
    code =
      "import sys; print('ready', flush=True); data = sys.stdin.buffer.read(); print('eof', len(data), flush=True)"

    port = Command.open(Fixture.python(), ["-c", code], line: 4096, stdin_eof: true)
    on_exit(fn -> Command.close(port) end)
    assert_receive {^port, {:data, {:eol, "ready"}}}, 5_000
    Port.command(port, String.duplicate("x", 200_000))
    assert :ok = Command.close_input(port)
    assert_receive {^port, {:data, {:eol, "eof 200000"}}}, 5_000
    assert_receive {^port, {:exit_status, 0}}, 5_000
    assert :closed = Command.close_input(port)
  end

  # A loaded VM can read a finished command's output for longer than the
  # supervisor's grace; only an owner that reads nothing for it loses the rest.
  test "a finished command's output waits for a slow owner, but not for a stalled one" do
    supervisor = Application.app_dir(:clay, "priv/process/supervise.py")

    reader = """
    import subprocess, sys, time
    pause, stall = float(sys.argv[2]), float(sys.argv[3])
    child = "import sys; sys.stdout.buffer.write(b'x' * 8388608)"
    argv = [sys.executable, "-I", sys.argv[1], "60000", "1000", "16777216", "", "",
            sys.executable, "-c", child]
    command = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    read = 0
    while data := command.stdout.read1(65536):
        time.sleep(stall if read == 0 else pause)
        read += len(data)
    print(command.wait(), read)
    """

    [slow, stalled] =
      [["0.025", "0"], ["0", "5"]]
      |> Enum.map(fn args ->
        Task.async(fn ->
          System.cmd(Fixture.python(), ["-I", "-c", reader, supervisor | args])
        end)
      end)
      |> Task.await_many(to_timeout(second: 30))

    assert slow == {"0 8388608\n", 0}
    assert {output, 0} = stalled
    assert [125, read] = output |> String.split() |> Enum.map(&String.to_integer/1)
    assert read < 8_388_608
  end

  test "a finite command that exceeds stdout's cap cannot report success" do
    code = "import sys; sys.stdout.write('x' * 150000)"

    assert {"stdout limit exceeded", 125} =
             Command.cmd(Fixture.python(), ["-c", code], max_output: 128_000)
  end

  test "a forking command reaches its deadline and KILL stops a TERM-resistant child" do
    port = Command.open(Fixture.python(), Fixture.args("fork"), timeout: 2_000, line: 4096)
    on_exit(fn -> Command.close(port) end)
    assert_receive {^port, {:data, {:eol, line}}}, 2000
    %{"parent" => parent, "child" => child} = Jason.decode!(line)
    assert_receive {^port, {:exit_status, 124}}, 5_000
    Fixture.assert_stopped([parent, child])
  end

  test "a parent exiting normally still cleans up its TERM-resistant child" do
    port = Command.open(Fixture.python(), Fixture.args("parent_exit"), timeout: 5000, line: 4096)
    on_exit(fn -> Command.close(port) end)
    assert_receive {^port, {:data, {:eol, line}}}, 2000
    %{"parent" => parent, "child" => child} = Jason.decode!(line)
    assert_receive {^port, {:exit_status, 0}}, 3000
    Fixture.assert_stopped([parent, child])
  end

  @tag spec: "clay.agent_runtime.stop"
  test "interrupt precedes TERM when a command keeps running" do
    code = """
    import signal, sys
    def interrupt(sig, frame): print("INT", flush=True)
    def terminate(sig, frame):
        print("TERM", flush=True)
        sys.exit(0)
    signal.signal(signal.SIGINT, interrupt)
    signal.signal(signal.SIGTERM, terminate)
    print("ready", flush=True)
    while True: signal.pause()
    """

    port = Command.open(Fixture.python(), ["-c", code], line: 4096)
    on_exit(fn -> Command.close(port) end)
    assert_receive {^port, {:data, {:eol, "ready"}}}, 2000
    assert :ok = Command.interrupt(port)
    assert_receive {^port, {:data, {:eol, "INT"}}}, 2000
    assert_receive {^port, {:data, {:eol, "TERM"}}}, 3000
    assert_receive {^port, {:exit_status, 143}}, 3000
  end

  test "cancellation waits for group cleanup even when the parent exits on TERM" do
    port = Command.open(Fixture.python(), Fixture.args("fork"), timeout: 10_000, line: 4096)
    assert_receive {^port, {:data, {:eol, line}}}, 2000
    %{"parent" => parent, "child" => child} = Jason.decode!(line)
    assert :ok = Command.stop(port)
    Fixture.assert_stopped([parent, child])
  end

  test "killing the port owner stops its descendants independently of BEAM cleanup" do
    test = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           port =
             Command.open(Fixture.python(), Fixture.args("fork"), timeout: 10_000, line: 4096)

           receive do
             {^port, {:data, {:eol, line}}} -> send(test, {:ready, Jason.decode!(line)})
           end

           receive do
             :never -> :ok
           end
         end}
      )

    ref = Elixir.Process.monitor(owner)
    assert_receive {:ready, %{"parent" => parent, "child" => child}}, 2000
    Elixir.Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    Fixture.assert_stopped([parent, child])
  end

  test "stdout floods with and without newlines stop at a byte cap" do
    for mode <- ["flood", "lines"] do
      assert {"stdout limit exceeded", 125} =
               Command.cmd(Fixture.python(), Fixture.args(mode), max_output: 128_000)
    end
  end

  @tag spec: "clay.agent_runtime.stdout_guard"
  test "agent_stream keeps a 64 MiB+ picture stream alive while still stopping runaway non-image floods" do
    # 68 lines x ~1 MiB base64 PNG each (~68 MiB total), covering Anthropic,
    # sorted-key MCP, and data-URL image shapes under a 64 MiB cap.
    picture_stream = """
    import json, sys
    payload = "iVBORw0KGgo" + ("A" * (1024 * 1024))
    for i in range(68):
        if i % 3 == 0:
            line = {"type": "user", "message": {"content": [{"type": "tool_result", "content": [{"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": payload}}]}]}}
        elif i % 3 == 1:
            line = {"data": payload, "mimeType": "image/png", "type": "image"}
        else:
            line = {"type": "image_url", "image_url": {"url": "data:image/png;base64," + payload}}
        sys.stdout.write(json.dumps(line) + "\\n")
    sys.stdout.write(json.dumps({"type": "result", "is_error": False, "result": "done"}) + "\\n")
    sys.stdout.flush()
    """

    port =
      Command.open(Fixture.python(), ["-c", picture_stream],
        line: 16 * 1024 * 1024,
        max_output: 64 * 1024 * 1024,
        agent_stream: true,
        timeout: to_timeout(second: 30)
      )

    on_exit(fn -> Command.close(port) end)

    {bytes, lines, status} = drain_agent_port(port, 0, 0)
    assert status == 0
    assert lines == 69
    assert bytes > 64 * 1024 * 1024

    # Runaway plain-text or non-image JSON output still trips exit 125.
    non_image_flood = """
    import json, sys
    chunk = "x" * 4096
    for _ in range(64):
        sys.stdout.write(json.dumps({"type": "assistant", "data": chunk}) + "\\n")
    """

    assert {"stdout limit exceeded", 125} =
             Command.cmd(Fixture.python(), ["-c", non_image_flood],
               max_output: 128_000,
               agent_stream: true
             )

    # An unterminated fake image line without a closing quote still trips exit 125.
    unterminated = """
    import sys
    sys.stdout.write('{"type":"image","data":"iVBORw0KGgo')
    sys.stdout.write('A' * (17 * 1024 * 1024))
    """

    assert {"stdout limit exceeded", 125} =
             Command.cmd(Fixture.python(), ["-c", unterminated],
               max_output: 128_000,
               agent_stream: true
             )
  end

  defp drain_agent_port(port, bytes, lines) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        drain_agent_port(port, bytes + byte_size(chunk) + 1, lines + 1)

      {^port, {:data, {:noeol, chunk}}} ->
        drain_agent_port(port, bytes + byte_size(chunk), lines)

      {^port, {:exit_status, status}} ->
        {bytes, lines, status}
    after
      30_000 ->
        flunk("timed out draining picture stream (bytes=#{bytes}, lines=#{lines})")
    end
  end

  # The design worker caps each command at 3.5 GiB inside its 2 TiB release
  # limit (CLAY_COMMAND_ADDRESS_SPACE); only the command gets it. macOS
  # refuses RLIMIT_AS, and Clay sets none there.
  if :os.type() != {:unix, :linux}, do: @tag(skip: "RLIMIT_AS is enforced on Linux")

  test "an address-space cap applies to the command alone; :infinity leaves it uncapped" do
    code = "import resource; print(resource.getrlimit(resource.RLIMIT_AS)[0])"
    cap = 3_758_096_384
    {uncapped, 0} = Command.cmd(Fixture.python(), ["-c", code])
    assert {"3758096384\n", 0} = Command.cmd(Fixture.python(), ["-c", code], address_space: cap)
    assert {^uncapped, 0} = Command.cmd(Fixture.python(), ["-c", code], address_space: :infinity)

    {output, status} =
      Command.cmd(Fixture.python(), ["-c", "bytearray(4 * 1024 ** 3)"], address_space: cap)

    assert status != 0 and output =~ "MemoryError"
  end

  test "the drain finds open commands by their supervisors' pids and waits for them to exit" do
    port = Command.open("/bin/sh", ["-c", "exec sleep 30"])
    {:os_pid, supervisor} = Port.info(port, :os_pid)
    assert supervisor in Command.os_pids()

    assert {:error, [^supervisor]} = Command.await_exit([supervisor], 200)
    Command.close(port)
    assert :ok = Command.await_exit([supervisor], 5_000)
    refute supervisor in Command.os_pids()
  end
end
