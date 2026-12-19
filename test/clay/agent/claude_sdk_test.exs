defmodule Clay.Agent.ClaudeSdkTest do
  # Claude turns through the real Agent SDK sidecar (priv/agent/claude_sdk),
  # against a claude CLI that replays wire recorded from real turns
  # (test/support/fake_claude_cli.py, test/fixtures/agent/claude_sdk). The
  # transport and the CLI are app config, so this runs alone.
  # shared: application config agent_interrupt_grace, agent_quiet_timeout, claude, claude_transport and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  alias Clay.{Agent, Chat, History, Projects}
  alias Clay.Agent.{Claude, Launch}

  @fake Path.expand("../../support/fake_claude_cli.py", __DIR__)
  @fixtures Path.expand("../../fixtures/agent/claude_sdk", __DIR__)

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_sdk_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    originals =
      for key <- [
            :workspace,
            :claude,
            :claude_transport,
            :agent_quiet_timeout,
            :agent_interrupt_grace
          ],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :claude, @fake)
    Application.put_env(:clay, :claude_transport, :sdk)
    log = Path.join(tmp, "cli.jsonl")
    System.put_env("FAKE_CLAUDE_LOG", log)

    on_exit(fn ->
      for {key, value} <- originals do
        case value do
          {:ok, v} -> Application.put_env(:clay, key, v)
          :error -> Application.delete_env(:clay, key)
        end
      end

      for var <- ~w(FAKE_CLAUDE_LOG FAKE_CLAUDE_SCENARIO FAKE_CLAUDE_RESUME_SCENARIO),
          do: System.delete_env(var)

      History.settle()
      File.rm_rf(tmp)
    end)

    slug = "zt_sdk_#{System.unique_integer([:positive])}"
    File.mkdir_p!(Path.join(tmp, "#{slug}/.clay"))
    File.write!(Path.join(tmp, "#{slug}/holder.scad"), "cube(10);\n")

    project =
      Projects.update(Projects.get!(slug),
        agent_backend: "claude",
        agent_settings: %{"claude" => %{"model" => "claude-haiku-5-5", "effort" => "low"}}
      )

    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    %{project: project, tmp: tmp, log: log}
  end

  defp scenario(name), do: System.put_env("FAKE_CLAUDE_SCENARIO", Path.join(@fixtures, name))

  # A scenario of its own, from steps.
  defp scenario(tmp, name, steps) do
    path = Path.join(tmp, name)
    File.write!(path, Enum.map_join(steps, "\n", &Jason.encode!/1))
    path
  end

  defp steps(name),
    do:
      Path.join(@fixtures, name)
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

  # What the SDK wrote to the CLI, as the fake logged it.
  defp wire(log) do
    for line <- String.split(File.read!(log), "\n", trim: true), do: Jason.decode!(line)
  end

  defp answers(log) do
    for %{"type" => "control_response", "response" => %{"response" => answer}} <- wire(log),
        do: answer
  end

  defp prompted?(log), do: Enum.any?(wire(log), &(&1["type"] == "user"))

  defp turn(project, text \\ "Make it 12 mm") do
    :ok = Agent.send_message(project.slug, text)
    assert_receive {:agent, :idle}, 60_000
    Projects.get!(project.slug)
  end

  defp entries(project, kind), do: for(%{"kind" => ^kind} = e <- Chat.history(project), do: e)

  @tag spec: "clay.drafting_rule.sdk_asks_per_call"
  test "owner mode allows Main writes without PreToolUse hooks while hosted and proposal forks enforce guards",
       %{
         project: p,
         tmp: tmp,
         log: log
       } do
    scenario("edit.jsonl")
    p = turn(p)

    # Owner mode uses bypassPermissions + allowDangerouslySkipPermissions, omits PreToolUse hooks,
    # keeps AskUserQuestion disabled, and allows Main writes.
    assert [%{"behavior" => "allow"}] =
             answers(log)
             |> Enum.filter(&Map.has_key?(&1, "behavior"))
             |> Enum.map(&Map.take(&1, ["behavior"]))

    init = Enum.find(wire(log), &match?(%{"request" => %{"subtype" => "initialize"}}, &1))
    refute get_in(init, ["request", "hooks", "PreToolUse"])

    assert entries(p, "denied") == []
    assert [%{"output" => output, "model" => "claude-haiku-5-5"}] = p.agent_usage
    assert output > 0

    {:ok, {_node, [_script], _env, %{input: [start]}}} = Claude.command(p, "Hi", nil, [])
    assert start.options.permissionMode == "bypassPermissions"
    assert start.options.allowDangerouslySkipPermissions == true
    assert start.options.disallowedTools == ["AskUserQuestion"]
    refute Map.has_key?(start.options, :settings)
    assert start.guard == false

    # Dangerous rm is not refused in owner mode.
    {owner_line, owner_decision} =
      Claude.permission(p, %{
        "id" => "rm-1",
        "tool_name" => "Bash",
        "tool_input" => %{"command" => "rm -rf tmp"},
        "decision_reason" => "Dangerous rm detected",
        "default_to_no" => true
      })

    assert owner_line.behavior == "allow"
    assert {:allow, _} = owner_decision

    # Proposal fork keeps PreToolUse hook enabled so contenders cannot write outside their own folder.
    fork = %{p | parent_id: Ecto.UUID.generate()}
    {:ok, {_node, [_script], _env, %{input: [fork_start]}}} = Claude.command(fork, "Hi", nil, [])
    assert fork_start.guard == true

    outside = Path.join(tmp, "parent_main.scad")

    {outside_line, {:deny, _}} =
      Claude.permission(fork, %{
        "id" => "out-1",
        "tool_name" => "Write",
        "tool_input" => %{"file_path" => outside}
      })

    assert outside_line.behavior == "deny"

    {own_main_line, {:allow, _}} =
      Claude.permission(fork, %{
        "id" => "own-1",
        "tool_name" => "Write",
        "tool_input" => %{"file_path" => Path.join(fork.dir, "holder.scad")}
      })

    assert own_main_line.behavior == "allow"

    # Hosted mode keeps every security check intact: Main writes denied, Dangerous rm denied, sandbox settings enforced.
    previous = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)
    Application.put_env(:clay, :hosted, true)

    {hosted_line, hosted_decision} =
      Claude.permission(p, %{
        "id" => "w-1",
        "tool_name" => "Write",
        "tool_input" => %{"file_path" => Path.join(p.dir, "holder.scad")}
      })

    assert hosted_line.behavior == "deny"
    assert {:deny, msg} = hosted_decision
    assert msg =~ "holder.scad is part of the main design"

    {hosted_rm, _} =
      Claude.permission(p, %{
        "id" => "rm-2",
        "tool_name" => "Bash",
        "tool_input" => %{"command" => "rm -rf tmp"},
        "decision_reason" => "Dangerous rm detected",
        "default_to_no" => true
      })

    assert hosted_rm.behavior == "deny"
  end

  @tag spec: "clay.agent_runtime.claude_results_add_up"
  test "a foreground sub-agent's notification inside the turn doesn't hold it open", %{
    project: p,
    tmp: tmp
  } do
    Application.put_env(:clay, :agent_quiet_timeout, 120_000)

    task = %{
      "type" => "system",
      "task_id" => "a-sub-agent",
      "tool_use_id" => "toolu_sub_agent",
      "session_id" => "7aa6e8b9-32a4-43ea-a31e-58cebe2afa43"
    }

    notes = [
      %{"emit" => Map.merge(task, %{"subtype" => "task_started", "is_backgrounded" => false})},
      %{"emit" => Map.merge(task, %{"subtype" => "task_notification", "status" => "completed"})}
    ]

    steps =
      Enum.flat_map(steps("edit.jsonl"), fn
        %{"emit" => %{"type" => "result"}} = step -> notes ++ [step]
        step -> [step]
      end)

    System.put_env("FAKE_CLAUDE_SCENARIO", scenario(tmp, "sub_agent.jsonl", steps))
    started = System.monotonic_time(:millisecond)
    p = turn(p)

    assert System.monotonic_time(:millisecond) - started < 60_000
    refute Enum.any?(entries(p, "status"), &(&1["level"] == "error"))
    assert [%{"output" => output}] = p.agent_usage
    assert output > 0
  end

  @tag spec: "clay.agent_runtime.claude_sdk_settings_guard"
  test "owner mode skips sandbox settings aborts while strict settings_check still catches bad sandbox settings",
       %{
         project: p,
         tmp: tmp,
         log: log
       } do
    [header | rest] = steps("edit.jsonl")

    errors = [
      %{"path" => "sandbox.enabled", "message" => "Expected boolean, but received string"}
    ]

    path =
      scenario(tmp, "dropped.jsonl", [Map.put(header, "settings", %{"errors" => errors}) | rest])

    System.put_env("FAKE_CLAUDE_SCENARIO", path)
    p = turn(p)

    refute Enum.any?(entries(p, "status"), &(&1["text"] =~ "sandbox settings didn't load"))
    assert prompted?(log)

    # Strict settings_check still rejects malformed sandbox settings when expected map is passed.
    expected = %{
      sandbox: %{enabled: true, filesystem: %{denyWrite: [Path.join(p.dir, "holder.scad")]}}
    }

    assert {:error, message} =
             Claude.settings_check(expected, %{"settings" => %{"errors" => errors}})

    assert message =~ "sandbox settings didn't load"
    assert message =~ "sandbox.enabled"
  end

  @tag spec: "clay.agent_runtime.claude_sdk_stop"
  test "Stop interrupts the turn immediately and retains usage from async teardown", %{
    project: p,
    log: log
  } do
    scenario("stop.jsonl")
    :ok = Agent.send_message(p.slug, "Run the long command")
    assert_receive {:chat, %{"kind" => "tool", "name" => "Bash"}}, 60_000
    Agent.stop_turn(p.slug)
    assert_receive {:agent, :idle}, 5_000
    assert_receive {:chat, %{"kind" => "status", "usage" => _}}, 60_000

    p = Projects.get!(p.slug)
    assert Enum.any?(entries(p, "status"), &(&1["text"] == "Stopped."))
    assert Enum.any?(wire(log), &match?(%{"request" => %{"subtype" => "interrupt"}}, &1))
    assert [%{"output" => 127, "cache_write" => 21_785}] = p.agent_usage
  end

  @tag spec: "clay.agent_runtime.claude_sdk_stop"
  test "Stop before the prompt goes ends the turn with turn_stopped and no prompt reaches Claude",
       %{
         project: p,
         tmp: tmp,
         log: log
       } do
    [header | rest] = steps("edit.jsonl")
    slow = scenario(tmp, "slow.jsonl", [Map.put(header, "settings_delay", 3) | rest])
    System.put_env("FAKE_CLAUDE_SCENARIO", slow)
    Phoenix.PubSub.subscribe(Clay.PubSub, "studio:#{p.id}")
    :ok = Agent.send_message(p.slug, "Make it 12 mm")
    assert_receive {:agent, :running}, 10_000
    Agent.stop_turn(p.slug)
    assert_receive {:agent, :idle}, 5_000
    assert Enum.any?(entries(Projects.get!(p.slug), "status"), &(&1["text"] == "Stopped."))
    refute File.exists?(log) and prompted?(log)

    # Terminal cue must never emit :turn_completed on an unreleased Claude SDK stop.
    {cues, _} = flush_studio_cues()
    refute Enum.any?(cues, &(&1.kind == :turn_completed))
  end

  @tag spec: "clay.agent_runtime.claude_sdk_stop"
  test "a turn that doesn't end on interrupt gets SIGINT", %{project: p, tmp: tmp} do
    Application.put_env(:clay, :agent_interrupt_grace, 200)

    stuck =
      Enum.flat_map(steps("stop.jsonl"), fn
        %{"await" => "interrupt"} = step -> [step, %{"sleep" => 120}]
        step -> [step]
      end)

    System.put_env("FAKE_CLAUDE_SCENARIO", scenario(tmp, "stuck.jsonl", stuck))
    :ok = Agent.send_message(p.slug, "Run the long command")
    assert_receive {:chat, %{"kind" => "tool", "name" => "Bash"}}, 60_000
    Agent.stop_turn(p.slug)
    assert_receive {:agent, :idle}, 30_000
    assert Enum.any?(entries(Projects.get!(p.slug), "status"), &(&1["text"] == "Stopped."))
  end

  @tag spec: "clay.agent_runtime.claude_sdk_stop"
  test "a line to a process that already exited is :closed, not a crash" do
    port = Launch.open({"/usr/bin/true", [], []}, System.tmp_dir!(), 10_000)
    assert_receive {^port, {:exit_status, 0}}, 10_000
    assert Launch.send_line(port, %{clay: "interrupt"}) == :closed
    assert Launch.send_line(nil, %{clay: "interrupt"}) == :closed
  end

  @tag spec: "clay.agent_runtime.claude_sdk_launch"
  test "a command without input lines reads an empty stdin, as codex exec needs" do
    port = Launch.open({"/bin/cat", [], []}, System.tmp_dir!(), 10_000)
    assert_receive {^port, {:exit_status, 0}}, 5_000
  end

  @tag spec: "clay.agent_runtime.claude_results_add_up"
  test "background work keeps the turn open past the quiet limit and both results count", %{
    project: p
  } do
    Application.put_env(:clay, :agent_quiet_timeout, 1_000)
    scenario("background.jsonl")
    p = turn(p)

    assert ["STARTED", "FINISHED"] = Enum.map(entries(p, "assistant"), & &1["text"])
    refute Enum.any?(entries(p, "status"), &(&1["level"] == "error"))

    results =
      for %{"emit" => %{"type" => "result", "usage" => u}} <- steps("background.jsonl"), do: u

    assert length(results) == 2
    assert [%{"output" => output}] = p.agent_usage
    assert output == Enum.sum(Enum.map(results, & &1["output_tokens"]))
  end

  # The CLI says idle right after the first result while the task still runs.
  # The notification turn must still be able to ask, and Stop must reach it.
  defp background_ask do
    steps = Enum.reject(steps("background.jsonl"), &Map.has_key?(&1, "sleep"))

    ask =
      steps
      |> Enum.find(&Map.has_key?(&1, "ask"))
      |> update_in(["ask"], fn request ->
        request
        |> Map.put("request_id", "after-idle")
        |> put_in(["request", "tool_use_id"], "toolu_after_idle")
        |> put_in(["request", "input"], %{
          "command" => "cp .clay/drafts/d1/a.scad .clay/drafts/d1/b.scad"
        })
      end)

    second_init =
      steps
      |> Enum.with_index()
      |> Enum.filter(fn {s, _} -> match?(%{"emit" => %{"subtype" => "init"}}, s) end)
      |> List.last()
      |> elem(1)

    List.insert_at(steps, second_init + 1, ask)
  end

  @tag spec: "clay.agent_runtime.claude_sdk_background"
  test "a background task's notification turn can still ask Clay", %{
    project: p,
    tmp: tmp,
    log: log
  } do
    System.put_env("FAKE_CLAUDE_SCENARIO", scenario(tmp, "bg-ask.jsonl", background_ask()))
    p = turn(p)

    assert ["STARTED", "FINISHED"] = Enum.map(entries(p, "assistant"), & &1["text"])

    assert Enum.any?(wire(log), fn
             %{"type" => "control_response", "response" => %{"request_id" => "after-idle"} = r} ->
               r["response"]["behavior"] == "allow"

             _ ->
               false
           end)
  end

  @tag spec: "clay.agent_runtime.claude_sdk_background"
  test "Stop during a background wait reaches Claude without the SIGINT fallback", %{
    project: p,
    tmp: tmp,
    log: log
  } do
    Application.put_env(:clay, :agent_interrupt_grace, 60_000)
    steps = steps("background.jsonl")
    first = Enum.find_index(steps, &match?(%{"emit" => %{"type" => "result"}}, &1))
    # The first result and the idle after it, then the wait.
    waiting = Enum.take(steps, first + 2) ++ [%{"await" => "interrupt"}]
    System.put_env("FAKE_CLAUDE_SCENARIO", scenario(tmp, "bg-stop.jsonl", waiting))

    :ok = Agent.send_message(p.slug, "Start it in the background")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "STARTED"}}, 60_000
    Agent.stop_turn(p.slug)
    assert_receive {:agent, :idle}, 20_000

    assert Enum.any?(entries(Projects.get!(p.slug), "status"), &(&1["text"] == "Stopped."))
    assert Enum.any?(wire(log), &match?(%{"request" => %{"subtype" => "interrupt"}}, &1))
  end

  @tag spec: "clay.agent_runtime.claude_sdk_resume"
  test "a session Claude no longer has is dropped and the turn starts fresh", %{
    project: p,
    tmp: tmp
  } do
    [header | _] = steps("edit.jsonl")
    gone = "No conversation found with session ID: gone-session"

    result = %{
      "type" => "result",
      "subtype" => "error_during_execution",
      "is_error" => true,
      "errors" => [gone]
    }

    # The CLI sends the error result first; the settings step fails the same way.
    for {name, stale} <- [
          {"result", [header, %{"emit" => result}, %{"exit" => 1}]},
          {"settings", [Map.put(header, "initialize_error", gone)]}
        ] do
      log = Path.join(tmp, "#{name}.log")
      System.put_env("FAKE_CLAUDE_LOG", log)
      System.put_env("FAKE_CLAUDE_RESUME_SCENARIO", scenario(tmp, "stale-#{name}.jsonl", stale))
      scenario("edit.jsonl")
      p = Projects.update(p, agent_sessions: %{"claude" => "gone-session"})
      p = turn(p)

      argvs = for %{"argv" => argv} <- wire(log), "--input-format" in argv, do: argv
      assert [first, second] = argvs, name
      assert "--resume=gone-session" in first
      refute Enum.any?(second, &String.starts_with?(&1, "--resume"))
      refute Enum.any?(entries(p, "status"), &(&1["text"] =~ "sandbox settings")), name
      assert p.agent_sessions["claude"] != "gone-session"
    end
  end

  @tag spec: "clay.drafting_rule.sdk_guard"
  test "owner mode does not kill turns on unasked Main writes while hosted still enforces unasked_main_write",
       %{
         project: p,
         tmp: tmp
       } do
    [header | rest] = steps("edit.jsonl")
    refused = Enum.find_index(rest, &Map.has_key?(&1, "ask"))
    {before, [_ask | after_ask]} = Enum.split(rest, refused)

    unasked =
      Enum.map(after_ask, fn
        %{
          "emit" =>
            %{"type" => "user", "message" => %{"content" => [%{"type" => "tool_result"} = r]}} = u
        } ->
          %{
            "emit" =>
              put_in(u, ["message", "content"], [
                %{r | "content" => "File written", "is_error" => false}
              ])
          }

        step ->
          step
      end)

    System.put_env(
      "FAKE_CLAUDE_SCENARIO",
      scenario(tmp, "unasked.jsonl", [header | before ++ unasked])
    )

    p = turn(p)

    refute Enum.any?(
             entries(p, "status"),
             &(&1["text"] =~ "main.scad changed without Clay's draft check")
           )

    guard = Claude.guard() |> Claude.guard_call("t1", Path.join(p.dir, "holder.scad"))
    assert Claude.unasked_main_write(p, guard, "t1") == nil

    previous = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)
    Application.put_env(:clay, :hosted, true)

    assert Claude.unasked_main_write(p, guard, "t1") =~
             "holder.scad changed without Clay's draft check"
  end

  @tag spec: "clay.agent_runtime.claude_sdk_eval"
  test "an eval turn runs through the same sidecar and answers", %{project: p, log: log} do
    Application.put_env(:clay, :eval_backends, ["claude"])
    on_exit(fn -> Application.delete_env(:clay, :eval_backends) end)
    scenario("edit.jsonl")

    result =
      Clay.Eval.Turn.run(
        p,
        "Make it 12 mm",
        [],
        nil,
        System.monotonic_time(:millisecond) + 60_000
      )

    assert result.error == nil
    assert is_binary(result.session)

    assert [%{"behavior" => "allow"}] =
             answers(log)
             |> Enum.filter(&Map.has_key?(&1, "behavior"))
             |> Enum.map(&Map.take(&1, ["behavior"]))

    assert entries(Projects.get!(p.slug), "denied") == []
  end

  @tag spec: "clay.agent_runtime.claude_sdk_launch"
  test "the sidecar's last lines arrive whole, however large", %{project: p, tmp: tmp} do
    [header, await | rest] = steps("edit.jsonl")
    big = String.duplicate("x", 3_000_000)

    tool_result = %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => big}]
      },
      "parent_tool_use_id" => nil
    }

    result = Enum.find(rest, &match?(%{"emit" => %{"type" => "result"}}, &1))
    path = scenario(tmp, "big.jsonl", [header, await, %{"emit" => tool_result}, result])
    System.put_env("FAKE_CLAUDE_SCENARIO", path)

    {:ok, command} = Claude.command(p, "Hi", nil, [])
    port = Launch.open(command, p.dir, 60_000)
    lines = read_port(port, "", [])

    assert %{"type" => "clay_settings"} =
             settings = Enum.find(lines, &(&1["type"] == "clay_settings"))

    assert Claude.settings_check(Launch.settings(command), settings) == :ok

    assert Enum.any?(lines, fn
             %{"type" => "user", "message" => %{"content" => [%{"content" => content}]}} ->
               content == big

             _ ->
               false
           end)

    assert List.last(lines)["type"] == "result"
  end

  @tag spec: "clay.agent_runtime.claude_sdk_launch"
  test "a CLI that dies after a large line still gets both lines and the error out", %{
    project: p,
    tmp: tmp
  } do
    [header, await | _] = steps("edit.jsonl")
    big = String.duplicate("y", 4_000_000)

    line = %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => big}]
      },
      "parent_tool_use_id" => nil
    }

    path = scenario(tmp, "dies.jsonl", [header, await, %{"emit" => line}, %{"exit" => 1}])
    System.put_env("FAKE_CLAUDE_SCENARIO", path)

    {:ok, command} = Claude.command(p, "Hi", nil, [])
    lines = read_port(Launch.open(command, p.dir, 60_000), "", [], 1)

    assert Enum.any?(lines, &match?(%{"message" => %{"content" => [%{"content" => ^big}]}}, &1))
    assert %{"type" => "clay_error", "message" => message} = List.last(lines)
    assert [{:done, ^message}] = Claude.decode(List.last(lines))
  end

  # Reads the sidecar until it exits, answering the settings check.
  defp read_port(port, partial, lines, status \\ 0) do
    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        read_port(port, partial <> chunk, lines, status)

      {^port, {:data, {:eol, chunk}}} ->
        line = Jason.decode!(partial <> chunk)
        if line["type"] == "clay_settings", do: Launch.send_line(port, %{clay: "go"})
        read_port(port, "", [line | lines], status)

      {^port, {:exit_status, ^status}} ->
        Enum.reverse(lines)
    after
      60_000 -> flunk("the sidecar never exited")
    end
  end

  @flat "Make the handle lie flat in the lid"

  # stop.jsonl's recorded turn: its Bash call, then the interrupt, then a result
  # that lists the messages the CLI took.
  defp listing(steps) do
    Enum.map(steps, fn
      %{"emit" => %{"type" => "result"} = result} ->
        %{"emit" => Map.put(result, "user_message_uuids", "__SEEN__")}

      step ->
        step
    end)
  end

  defp finished(text) do
    %{"emit" => result} =
      Enum.find(steps("stop.jsonl"), &match?(%{"emit" => %{"type" => "result"}}, &1))

    result
    |> Map.drop(["errors"])
    |> Map.merge(%{
      "subtype" => "success",
      "is_error" => false,
      "result" => text,
      "user_message_uuids" => "__SEEN__"
    })
  end

  # The CLI goes idle after its result, and only then does the SDK close its stdin.
  defp idle do
    steps("stop.jsonl")
    |> Enum.filter(
      &match?(%{"emit" => %{"subtype" => "session_state_changed", "state" => "idle"}}, &1)
    )
    |> List.last()
  end

  defp reply(text) do
    %{"emit" => %{"message" => message} = assistant} =
      Enum.find(steps("stop.jsonl"), &match?(%{"emit" => %{"type" => "assistant"}}, &1))

    %{
      "emit" =>
        Map.put(assistant, "message", %{
          message
          | "id" => "msg_flat",
            "content" => [%{"type" => "text", "text" => text}]
        })
    }
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "a message sent mid-turn reaches the running turn at its next step, in the same turn", %{
    project: p,
    tmp: tmp,
    log: log
  } do
    [header | rest] = steps("stop.jsonl")
    {before, _} = Enum.split_while(rest, &(&1 != %{"await" => "interrupt"}))

    steps =
      [header | before] ++
        [
          %{"await" => "user"},
          reply("A flat handle it is."),
          %{"emit" => finished("A flat handle it is.")},
          idle()
        ]

    System.put_env("FAKE_CLAUDE_SCENARIO", scenario(tmp, "steer.jsonl", steps))

    :ok = Agent.send_message(p.slug, "Build a carry handle")
    assert_receive {:chat, %{"kind" => "tool", "name" => "Bash"}}, 60_000
    :ok = Agent.send_message(p.slug, @flat)

    assert_receive {:chat,
                    %{"kind" => "user", "id" => steer_id, "delivery_state" => "sending"} = sent},
                   10_000

    refute sent["steered"]

    assert_receive {:chat,
                    %{"kind" => "message_state", "message" => ^steer_id, "state" => "accepted"}},
                   60_000

    assert_receive {:agent, :idle}, 60_000

    p = Projects.get!(p.slug)

    assert [%{"message" => %{"content" => [%{"text" => @flat}]}}] =
             for(%{"type" => "user", "priority" => "next"} = m <- wire(log), do: m)

    assert [
             %{"text" => "Build a carry handle"},
             %{
               "id" => ^steer_id,
               "text" => @flat,
               "queued" => true,
               "delivery_state" => "sending"
             }
           ] = entries(p, "user")

    assert Enum.any?(
             entries(p, "message_state"),
             &(&1["message"] == steer_id and &1["state"] == "accepted")
           )

    assert [_one] = entries(p, "turn_start")
    assert Enum.any?(entries(p, "assistant"), &(&1["text"] == "A flat handle it is."))
    assert Enum.count(wire(log), &Map.has_key?(&1, "argv")) == 1
  end

  @tag spec: ["clay.agent_runtime.mid_turn_input", "clay.agent_runtime.claude_sdk_stop"]
  test "Stop declines an unconsumed steer without auto-restarting, and Send now runs it cleanly",
       %{
         project: p,
         tmp: tmp,
         log: log
       } do
    [header | rest] = steps("stop.jsonl")

    # Like the real CLI, the first one keeps a message it hadn't taken through
    # the interrupt and runs it next, unless the sidecar closes it.
    ran_after_stop = [
      %{"await" => "user"},
      reply("RAN AFTER STOP"),
      %{"emit" => finished("RAN AFTER STOP")},
      idle()
    ]

    System.put_env(
      "FAKE_CLAUDE_SCENARIO",
      scenario(tmp, "stop.jsonl", [header | listing(rest)] ++ ran_after_stop)
    )

    :ok = Agent.send_message(p.slug, "Run the long command")
    assert_receive {:chat, %{"kind" => "tool", "name" => "Bash"}}, 60_000

    init = Enum.find(rest, &match?(%{"emit" => %{"type" => "system", "subtype" => "init"}}, &1))

    next =
      scenario(tmp, "next.jsonl", [
        header,
        %{"await" => "user"},
        init,
        %{"emit" => finished("Done.")},
        idle()
      ])

    System.put_env("FAKE_CLAUDE_SCENARIO", next)
    System.put_env("FAKE_CLAUDE_RESUME_SCENARIO", next)

    :ok = Agent.send_message(p.slug, @flat)

    assert_receive {:chat, %{"kind" => "user", "delivery_state" => "sending", "id" => request}},
                   10_000

    Agent.stop_turn(p.slug)

    assert_receive {:chat,
                    %{"kind" => "message_state", "message" => ^request, "state" => "declined"}},
                   10_000

    assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    # Plain Stop must NEVER auto-restart work: the unconsumed steer stays paused & editable.
    refute_receive {:chat, %{"kind" => "turn_start", "requests" => [^request]}}, 150
    assert [%{id: ^request, state: :declined, paused: true}] = Agent.pending_queue(p.slug)

    # Explicitly sending it starts the next turn cleanly, and the stopped CLI never ran it.
    assert :ok = Agent.send_queued_now(p.slug, request)
    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^request]}}, 60_000
    assert_receive {:agent, :idle}, 60_000

    p = Projects.get!(p.slug)

    assert [_, %{"id" => ^request, "text" => @flat, "delivery_state" => "sending"}] =
             entries(p, "user")

    assert [_, _] = entries(p, "turn_start")

    # The first CLI got it mid-turn and stopped without running it; the second got it as its prompt.
    assert [_, _] = for(%{"argv" => _} <- wire(log), do: :spawned)

    assert [%{"message" => %{"content" => [%{"text" => prompt}]}}] =
             wire(log)
             |> Enum.filter(&(&1["type"] == "user" and is_nil(&1["priority"])))
             |> Enum.drop(1)

    assert prompt =~ @flat
    refute Enum.any?(entries(p, "assistant"), &(&1["text"] == "RAN AFTER STOP"))
  end

  defp flush_studio_cues(acc \\ []) do
    receive do
      {:studio_cues, _, %{cues: cues}} -> flush_studio_cues(acc ++ cues)
    after
      50 -> {acc, :ok}
    end
  end
end
