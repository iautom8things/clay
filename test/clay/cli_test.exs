defmodule Clay.CliTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :integration

  alias Clay.{Cli, ProcessFixture}

  test "a chatty Python helper hits an absolute deadline despite continuous progress" do
    test = self()
    started = System.monotonic_time(:millisecond)

    assert {:error, "timed out"} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("chatty"),
               timeout: 2_000,
               idle_timeout: 5_000,
               on_event: fn event -> send(test, {:event, event}) end,
               on_timeout: fn reason -> send(test, {:timeout, reason}) end
             )

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 2_000
    assert_received {:timeout, :deadline}
    assert_received {:event, %{"parent" => parent}}
    ProcessFixture.assert_stopped([parent])
  end

  test "inactivity can stop a silent helper before its absolute deadline" do
    test = self()
    # Leave the absolute watchdog far beyond inactivity and assert which limit fired.
    assert {:error, "timed out"} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("sleep"),
               timeout: to_timeout(minute: 1),
               idle_timeout: 2_000,
               on_event: fn event -> send(test, {:event, event}) end,
               on_timeout: fn reason -> send(test, {:timeout, reason}) end
             )

    assert_received {:timeout, :idle}
    assert_received {:event, %{"parent" => parent}}
    ProcessFixture.assert_stopped([parent])
  end

  test "protocol results and errors retain their public shape" do
    assert {:ok, %{"event" => "done", "value" => "ok"}} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("done"), [])

    assert {:error, "bad input"} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("error"), [])

    assert {:error, %{"event" => "error", "message" => "bad input"}} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("error"), error_event: true)
  end

  test "an unterminated stdout line cannot accumulate without a limit" do
    assert {:error, "stdout line limit exceeded"} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("long_line"), [])
  end

  test "a stdout flood with short lines stops at the total byte cap" do
    assert {:error, "stdout limit exceeded"} =
             Cli.run(ProcessFixture.python(), ProcessFixture.args("lines"), max_output: 128_000)
  end

  @tag spec: "clay.agent_runtime.cli_json_events"
  test "an undecodable final event line reports invalid JSON with its prefix instead of without a result" do
    bad_line =
      ~s({"event": "done", "thickness": NaN, "padding": ") <>
        String.duplicate("x", 300) <> ~s("})

    code = "import sys; print(#{inspect(bad_line)}, flush=True)"

    assert {:error, msg} = Cli.run(ProcessFixture.python(), ["-c", code], [])
    assert String.starts_with?(msg, "clay-py's result wasn't valid JSON: ")
    assert msg =~ ~s("thickness": NaN)
    assert String.length(msg) <= String.length("clay-py's result wasn't valid JSON: ") + 200
  end

  @tag spec: "clay.agent_runtime.cli_json_events"
  test "clay-py events sanitize NaN and infinity so Clay.Cli decodes the done event cleanly" do
    py_src = Path.join(Application.fetch_env!(:clay, :py_project), "src")
    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    project = Application.fetch_env!(:clay, :py_project)

    code = """
    import math, numpy as np
    from clay_py import events
    events.progress("Checking", float("nan"))
    events.emit("done", thickness=math.inf, score=float("nan"), arr=np.array([1.5, np.nan, -np.inf]))
    """

    assert {:ok,
            %{"event" => "done", "thickness" => nil, "score" => nil, "arr" => [1.5, nil, nil]}} =
             Cli.run(uv, ["run", "--quiet", "--project", project, "python", "-c", code],
               env: [{"PYTHONPATH", py_src}]
             )
  end
end
