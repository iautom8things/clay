defmodule Clay.Plugins.RunnerTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry
  @moduletag :integration

  alias Clay.Plugins
  alias Clay.Plugins.Runner

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-runner-test-#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, "work"))
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp request(m, params, inputs \\ %{}) do
    %{
      "api_version" => 1,
      "plugin" => %{"id" => m["id"], "version" => m["version"], "dir" => m["dir"]},
      "run_id" => "test",
      "mode" => "run",
      "inputs" => inputs,
      "params" => params,
      "context" => %{"printer" => %{"id" => "x1c"}, "fit" => %{"slip" => 0.2}}
    }
  end

  defp object do
    %{"id" => "a", "bbox" => %{"min" => [0, 0, 0], "max" => [1, 1, 1], "size" => [1, 1, 1]}}
  end

  test "a user error comes back as its message", %{dir: dir} do
    m = Plugins.get("crash")

    assert {:error, :error, "a isn't closed: run repair first.", %{exit: 1}} =
             Runner.run(m, request(m, %{"mode" => "user"}, %{"object" => object()}), dir)
  end

  test "a crash names the plugin and keeps the traceback out of the message", %{dir: dir} do
    m = Plugins.get("crash")

    assert {:error, :error, "crash failed: RuntimeError: boom", %{exit: 3, detail: detail}} =
             Runner.run(m, request(m, %{"mode" => "crash"}, %{"object" => object()}), dir)

    assert detail =~ "Traceback"
  end

  test "an exit without a result is a crash with the last stderr line", %{dir: dir} do
    m = Plugins.get("crash")

    assert {:error, :error, "crash crashed: traceback-ish noise", %{exit: 7}} =
             Runner.run(m, request(m, %{"mode" => "exit"}, %{"object" => object()}), dir)

    assert File.read!(Path.join(dir, "stderr.log")) =~ "traceback-ish noise"
  end

  test "an immediate exit before reading input returns an error", %{dir: dir} do
    m = exiting_plugin(dir)

    assert {:error, :error, "early_exit crashed: startup failed", %{exit: 7, detail: nil}} =
             Runner.run(m, request(m, %{}), dir)

    assert File.read!(Path.join(dir, "stderr.log")) == "startup failed\n"
  end

  test "a port closed before the request write preserves queued events and exit status", %{
    dir: dir
  } do
    m = exiting_plugin(dir)
    test = self()
    on_event = fn event -> send(test, {:event, event}) end

    assert {:error, :error, "early_exit crashed: startup failed", %{exit: 7, detail: nil}} =
             Runner.run(m, request(m, %Clay.PluginExitRequest{}), dir, on_event: on_event)

    assert_received {:event, %{"event" => "log", "message" => "exiting"}}
    assert File.read!(Path.join(dir, "stderr.log")) == "startup failed\n"

    assert Path.join(dir, "events.jsonl") |> File.read!() |> Jason.decode!() ==
             %{"event" => "log", "message" => "exiting"}

    refute_received {_port, {:exit_status, _}}
    refute_received {:plugin_timeout, _}
  end

  defp exiting_plugin(dir) do
    script = Path.join(dir, "exit.sh")

    File.write!(script, """
    #!/bin/sh
    printf '%s\\n' '{"event":"log","message":"exiting"}'
    printf '%s\\n' 'startup failed' >&2
    exit 7
    """)

    File.chmod!(script, 0o755)

    %{
      "id" => "early_exit",
      "version" => "1.0.0",
      "dir" => dir,
      "runtime" => %{"env" => "system", "entry" => "exit.sh", "timeout_s" => 10}
    }
  end

  test "a timeout stops the plugin and what it started", %{dir: dir} do
    m = Plugins.get("slow")
    test = self()
    on_event = fn e -> send(test, {:event, e}) end

    assert {:error, :timeout, "slow took longer than 2 s and was stopped.", _} =
             Runner.run(m, request(m, %{"seconds" => 30}), dir, on_event: on_event)

    assert_received {:event, %{"event" => "progress", "stage" => "Waiting"}}
    refute alive?(child_pid(dir))
  end

  test "a cancel stops it at once", %{dir: dir} do
    m = Plugins.get("slow")
    test = self()

    runner =
      spawn(fn ->
        send(
          test,
          {:done,
           Runner.run(m, request(m, %{"seconds" => 30}), dir, timeout: to_timeout(minute: 1))}
        )
      end)

    wait_for(fn -> File.exists?(Path.join(dir, "work/child.pid")) end)
    send(runner, :clay_plugin_cancel)

    assert_receive {:done, {:error, :cancelled, "Cancelled from the phone.", %{duration_s: s}}},
                   10_000

    assert s < 10
    refute alive?(child_pid(dir))
  end

  defp child_pid(dir), do: dir |> Path.join("work/child.pid") |> File.read!() |> String.trim()

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  defp wait_for(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("timed out")
      # sleep-ok: polls a child process pidfile created outside the BEAM
      true -> Process.sleep(10) && wait_for(fun, tries - 1)
    end
  end
end
