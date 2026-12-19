defmodule Clay.Agent.Codex.AppServerTurnTest do
  # shared: application config codex, codex_app_server_probe, codex_transport, workspace is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  import Phoenix.LiveViewTest

  alias Clay.{Agent, Chat, History, Projects, Proposals}
  alias Clay.Agent.{Codex, Launch}

  @moduletag :tmp_dir
  @moduletag spec: "clay.agent_runtime.codex_turn"
  @binary Path.expand("../../fixtures/codex/turns/server.py", __DIR__)

  setup %{tmp_dir: tmp} do
    existing_agents = MapSet.new(DynamicSupervisor.which_children(Clay.AgentSup), &elem(&1, 1))

    originals =
      for key <- [:workspace, :codex, :codex_transport, :codex_app_server_probe],
          do: {key, Application.fetch_env(:clay, key)}

    env =
      for key <- ~w(CODEX_HOME CODEX_TURN_FIXTURE CODEX_TURN_VERSION CODEX_TURN_LOG),
          do: {key, System.get_env(key)}

    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :codex, @binary)
    Application.put_env(:clay, :codex_transport, :app_server)
    System.put_env("CODEX_HOME", tmp)
    System.put_env("CODEX_TURN_FIXTURE", "fresh")
    System.delete_env("CODEX_TURN_VERSION")
    System.delete_env("CODEX_TURN_LOG")
    {:ok, project} = Projects.create("Codex turn")

    project =
      Projects.update(project,
        agent_backend: "codex",
        agent_settings: %{"codex" => %{"model" => "gpt-6-luna", "effort" => "low"}}
      )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Clay.AgentSup),
          not MapSet.member?(existing_agents, pid),
          do: DynamicSupervisor.terminate_child(Clay.AgentSup, pid)

      Clay.FakeAgentCLI.restore_env(originals)

      for {key, value} <- env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      History.settle()
    end)

    %{project: project}
  end

  test "chat reads recorded text and usage, then reuses the exec session through the same driver",
       %{project: project} do
    Application.put_env(:clay, :codex_app_server_probe, fn _ ->
      {:ok,
       %{
         account: %{"type" => "apiKey"},
         limits: %{"primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}},
         models: []
       }}
    end)

    Clay.CodexProbeTestHelper.warm()
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    assert :ok = Agent.send_message(project.slug, "hello")
    assert_receive {:chat_draft, delta}, 10_000
    assert is_binary(delta)
    assert_receive {:agent, :idle}, 30_000
    project = Projects.get!(project.slug)

    assert [
             %{
               "model" => "gpt-6-luna",
               "effort" => "low",
               "output" => 91,
               "payer" => "plan",
               "plan" => %{"used_percent" => used}
             }
           ] = project.agent_usage

    refute used == 88

    assert Enum.any?(
             Chat.history(project),
             &(&1["kind"] == "assistant" and String.starts_with?(&1["text"], "RECORDING_FRESH"))
           )

    System.put_env("CODEX_TURN_FIXTURE", "resume")
    id = recorded_exec_session()
    project = Projects.update(project, agent_sessions: %{"codex" => id})
    assert :ok = Agent.send_message(project.slug, "remember the marker")
    assert_receive {:agent, :idle}, 30_000
    project = Projects.get!(project.slug)
    assert project.agent_sessions["codex"] == id

    assert %{"ordinary_input" => 16362, "cache_read" => 11520, "output" => 9} =
             List.last(project.agent_usage)
  end

  describe "LiveView stop feedback" do
    setup :register_and_log_in_local_owner

    @tag spec: ["clay.agent_runtime.codex_turn", "clay.agent_runtime.stop"]
    test "Stop mid-tool retains usage on one stopped card", %{project: project, conn: conn} do
      System.put_env("CODEX_TURN_FIXTURE", "interrupt")
      start_supervised!({Agent, project.slug})
      Chat.subscribe(Clay.Project.key(project))
      {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
      assert :ok = Agent.send_message(project.slug, "run a tool")
      await_shell()
      Agent.stop_turn(project.slug)
      assert_receive {:agent, :idle}, 5_000
      assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}
      assert_receive {:chat, %{"kind" => "status", "usage" => _}}, 30_000
      project = Projects.get!(project.slug)
      assert [%{"output" => 171, "cache_read" => 57472}] = project.agent_usage
      assert has_element?(view, "#chat-entries", "Stopped.")
      assert has_element?(view, "#chat-entries .kc-turn")
      refute has_element?(view, "#chat-entries .kc-turn ~ .kc-turn")
      {:ok, reloaded, _} = live(conn, ~p"/p/#{project.id}")
      assert has_element?(reloaded, "#chat-entries", "Stopped.")
      refute has_element?(reloaded, "#chat-entries .kc-turn ~ .kc-turn")
    end
  end

  test "a missing saved thread retries once fresh and replaces its session", %{
    project: project,
    tmp_dir: tmp
  } do
    log = Path.join(tmp, "thread-methods")
    System.put_env("CODEX_TURN_LOG", log)
    System.put_env("CODEX_TURN_FIXTURE", "missing-resume")
    project = Projects.update(project, agent_sessions: %{"codex" => "missing"})
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    assert :ok = Agent.send_message(project.slug, "hello")
    assert_receive {:agent, :idle}, 30_000
    assert File.read!(log) == "thread/resume\nthread/start\n"
    session = Projects.get!(project.slug).agent_sessions["codex"]
    assert is_binary(session) and session != "missing"
    assert Enum.any?(Chat.history(project), &(&1["kind"] == "assistant"))
    refute Enum.any?(Chat.history(project), &(&1["level"] == "error"))
  end

  test "supervisor exits 124 and 125 report their causes without a Codex repair message", %{
    project: project
  } do
    System.put_env("CODEX_TURN_FIXTURE", "interrupt")
    pid = start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))

    for {status, message} <- [{124, "ran out of time"}, {125, "stdout limit"}] do
      assert :ok = Agent.send_message(project.slug, "run a tool")
      await_shell()
      port = :sys.get_state(pid).port
      send(pid, {port, {:exit_status, status}})
      assert_receive {:agent, :idle}, 30_000

      errors =
        for %{"kind" => "status", "level" => "error", "text" => text} <- Chat.history(project),
            do: text

      assert Enum.any?(errors, &String.contains?(&1, message))
      refute Enum.any?(errors, &String.contains?(&1, "Update Codex"))
    end
  end

  @tag spec: ["clay.agent_runtime.codex_turn", "clay.agent_runtime.tools_required"]
  test "chat and eval fail a broken MCP startup without keeping a new session", %{
    project: project
  } do
    System.put_env("CODEX_TURN_FIXTURE", "broken")
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    assert :ok = Agent.send_message(project.slug, "hello")
    assert_receive {:agent, :idle}, 30_000
    assert Projects.get!(project.slug).agent_sessions == %{}

    assert Enum.any?(
             Chat.history(project),
             &String.contains?(&1["text"] || "", "Clay's tools didn't load")
           )

    result =
      Clay.Eval.Turn.run(project, "hello", [], nil, System.monotonic_time(:millisecond) + 10_000)

    assert result.error =~ "Clay's tools didn't load"
    assert result.calls == []
    assert result.replies == []
  end

  test "Save-as-eval replays keep tool facts, replies and usage", %{project: project} do
    Application.put_env(:clay, :codex_app_server_probe, fn _ ->
      {:ok,
       %{
         account: %{"type" => "chatgpt"},
         limits: %{"primary" => %{"usedPercent" => 88, "windowDurationMins" => 300}},
         models: []
       }}
    end)

    Clay.CodexProbeTestHelper.warm()

    result =
      Clay.Eval.Turn.run(project, "hello", [], nil, System.monotonic_time(:millisecond) + 15_000)

    assert result.error == nil
    assert [%{"name" => "project_status", "error" => false, "result" => text}] = result.calls
    assert is_binary(text)
    assert ["RECORDING_FRESH" <> _] = result.replies
    assert %{"output" => 91, "plan" => %{"used_percent" => used}} = result.usage
    refute used == 88
  end

  test "Compare contenders finish through the app-server driver", %{project: project} do
    picks = for _ <- 1..2, do: %{backend: "codex", model: "gpt-6-luna", effort: "low"}
    assert {:ok, round} = Proposals.start(project, "hello", picks)

    for contender <- round.proposals do
      Chat.subscribe(contender.project.id)
      # Subscription can follow completion, so inspect the public round as well.
      await_proposal(project, round.id, contender.id)
    end

    assert Enum.all?(Proposals.round(project, round.id).proposals, &(&1.state == :done))

    for contender <- round.proposals do
      assert [%{"model" => "gpt-6-luna", "output" => 91}] =
               Projects.get!(contender.project.id).agent_usage
    end
  end

  test "launch preserves images, instructions, policy and stdin; missing and old CLIs give a repair message",
       %{project: project} do
    assert Config.Reader.read!("config/config.exs", env: :test)[:clay][:codex_transport] == :exec

    assert Config.Reader.read!("config/config.exs", env: :dev)[:clay][:codex_transport] ==
             :app_server

    {:ok, {_, args, env, extra} = command} = Codex.command(project, "hello", nil, ["image.png"])
    assert "app-server" in args
    assert extra.stdin_eof
    assert extra.codex.thread.approvalPolicy == "never"
    assert extra.codex.thread.sandbox == "danger-full-access"
    refute ~s(default_permissions="clay") in args
    assert extra.codex.thread.config["mcp_servers"]["clay"].required

    fork = %{project | parent_id: Ecto.UUID.generate()}
    {:ok, {_, fork_args, _, fork_extra}} = Codex.command(fork, "hello", nil, [])
    refute Map.has_key?(fork_extra.codex.thread, :sandbox)
    assert ~s(default_permissions="clay") in fork_args

    refute Enum.any?(
             Map.keys(extra.codex.thread.config),
             &String.starts_with?(&1, "mcp_servers.")
           )

    assert is_binary(extra.codex.thread.developerInstructions)
    assert [%{type: "text"}, %{type: "localImage", path: image}] = extra.codex.input
    assert image == Path.join(project.dir, "image.png")

    contains_token =
      String.contains?(inspect(extra), elem(List.keyfind(env, "CLAY_MCP_TOKEN", 0), 1))

    refute contains_token
    assert Launch.codex(command) == extra.codex
    port = Launch.open(command, project.dir, 10_000)
    on_exit(fn -> Clay.Process.close(port) end)
    assert :ok = Clay.Process.close_input(port)
    assert_receive {^port, {:exit_status, 0}}, 5_000

    for version <- ["codex-cli 0.160.0", "unrecognized"] do
      System.put_env("CODEX_TURN_VERSION", version)
      assert command_error(project) =~ "0.166.0"
    end

    Application.put_env(:clay, :codex, "/missing/codex")
    assert command_error(project) =~ ":exec"
    Application.put_env(:clay, :codex_transport, :exec)
    assert {:ok, {_, ["exec" | _], _}} = Codex.command(project, "hello", nil, [])
  end

  defp recorded_exec_session do
    Path.expand("../../fixtures/codex/turns/resume.seed.jsonl", __DIR__)
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
    |> Enum.find(&(&1["type"] == "thread.started"))
    |> Map.fetch!("thread_id")
  end

  test "the update idle check sees the supervised app-server process", %{
    project: project,
    tmp_dir: tmp
  } do
    binary = Path.join(tmp, "codex")
    File.ln_s!(@binary, binary)
    Application.put_env(:clay, :codex, binary)
    {:ok, command} = Codex.command(project, "hello", nil, [])
    port = Launch.open(command, project.dir, 10_000)
    on_exit(fn -> Clay.Process.close(port) end)
    source = File.read!("bin/clay")
    [_, function] = Regex.run(~r/(turn_running\(\) \{.*?\n\})/s, source)

    script =
      "LABEL=test\nlaunchctl() { echo 'pid = #{System.pid()}'; }\n#{function}\nturn_running"

    assert {"", 0} = System.cmd("/bin/zsh", ["-c", script])
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "a message sent mid-turn goes into the running turn through turn/steer", %{
    project: project,
    tmp_dir: tmp
  } do
    log = Path.join(tmp, "turn-log")
    System.put_env("CODEX_TURN_LOG", log)
    System.put_env("CODEX_TURN_FIXTURE", "steer")
    assert Agent.steers?(project)
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    assert :ok = Agent.send_message(project.slug, "run a tool")
    await_shell()
    assert :ok = Agent.send_message(project.slug, "make the handle lie flat")

    assert_receive {:chat,
                    %{"kind" => "user", "id" => steer_id, "delivery_state" => "sending"} = sent},
                   10_000

    refute sent["steered"]

    assert_receive {:chat,
                    %{"kind" => "message_state", "message" => ^steer_id, "state" => "accepted"}},
                   30_000

    assert_receive {:agent, :idle}, 30_000
    # idle/2 starts any leftover turn in the same callback; this call waits for it.
    assert Agent.status(project.slug) == :idle

    assert [%{"expectedTurnId" => turn, "input" => [%{"text" => "make the handle lie flat"}]}] =
             steers(log)

    assert is_binary(turn)
    history = Chat.history(project)
    assert [_one] = for(%{"kind" => "turn_start"} = e <- history, do: e)

    assert [
             _,
             %{
               "id" => ^steer_id,
               "text" => "make the handle lie flat",
               "delivery_state" => "sending"
             }
           ] =
             for(%{"kind" => "user"} = e <- history, do: e)

    assert Enum.any?(
             history,
             &(&1["kind"] == "message_state" and &1["message"] == steer_id and
                 &1["state"] == "accepted")
           )

    refute Enum.any?(history, &(&1["text"] == "Stopped."))
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "a message the running turn refuses transitions to declined and starts the next turn", %{
    project: project,
    tmp_dir: tmp
  } do
    log = Path.join(tmp, "turn-log")
    System.put_env("CODEX_TURN_LOG", log)
    System.put_env("CODEX_TURN_FIXTURE", "steer-refused")
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    assert :ok = Agent.send_message(project.slug, "run a tool")
    await_shell()
    assert :ok = Agent.send_message(project.slug, "make the handle lie flat")

    assert_receive {:chat, %{"kind" => "user", "delivery_state" => "sending", "id" => id}}, 10_000

    assert_receive {:chat, %{"kind" => "message_state", "message" => ^id, "state" => "declined"}},
                   10_000

    assert_receive {:chat, %{"kind" => "turn_start", "requests" => [^id]}}, 30_000
    assert_receive {:agent, :idle}, 30_000
    assert_receive {:agent, :idle}, 30_000
    assert [_] = steers(log)
    assert [_, _] = for(%{"kind" => "turn_start"} <- Chat.history(project), do: :turn)
  end

  defp steers(log) do
    for line <- String.split(File.read!(log), "\n", trim: true),
        {:ok, %{"steer" => steer}} <- [Jason.decode(line)],
        do: steer
  end

  defp await_shell do
    receive do
      {:chat, %{"kind" => "tool", "name" => "shell"}} -> :ok
      _ -> await_shell()
    after
      10_000 -> flunk("recorded shell tool didn't start")
    end
  end

  defp command_error(project) do
    case Codex.command(project, "hello", nil, []) do
      {:error, error} -> Exception.message(error)
      _ -> flunk("expected an actionable launch error")
    end
  end

  defp await_proposal(project, round, id, attempts \\ 100)
  defp await_proposal(_project, _round, _id, 0), do: flunk("proposal didn't finish")

  defp await_proposal(project, round, id, attempts) do
    proposal = Enum.find(Proposals.round(project, round).proposals, &(&1.id == id))

    if proposal.state in [:queued, :running] do
      receive do
      after
        100 -> await_proposal(project, round, id, attempts - 1)
      end
    else
      assert proposal.state == :done
    end
  end
end
