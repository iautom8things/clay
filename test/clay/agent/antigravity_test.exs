defmodule Clay.Agent.AntigravityTest do
  # shared: application config antigravity, antigravity_dev, hosted, local and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent
  @moduletag :integration
  alias Clay.{Agent, Chat, History, Projects}
  alias Clay.Agent.{Antigravity, Backend, Usage}
  alias Clay.Agent.Antigravity.Setup
  import Bitwise

  @moduletag spec: "agents.antigravity.transport"
  @fixtures Jason.decode!(File.read!("test/fixtures/antigravity/frames.json"))
  @action_types Map.new(
                  ~w(delta text thought tool tool_open tool_closed call result session done)a,
                  &{Atom.to_string(&1), &1}
                )

  setup do
    root = Path.join(File.cwd!(), "tmp/acp-test-#{System.unique_integer([:positive])}")

    originals =
      for key <- [:antigravity, :antigravity_dev, :local, :hosted, :workspace],
          do: {key, Application.fetch_env(:clay, key)}

    env =
      for key <-
            ~w(CLAY_FAKE_ACP_MODE CLAY_FAKE_ACP_LOG CLAY_FAKE_ACP_STOP CLAY_FAKE_ACP_HTTP GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS),
          do: {key, System.get_env(key)}

    File.mkdir_p!(root)
    fake = Path.expand("test/support/fake_acp_agent")

    Application.put_env(:clay, :antigravity,
      platform: {{:unix, :darwin}, "aarch64"},
      cli: false,
      root: Path.join(root, "runtime"),
      binary: fake
    )

    Application.put_env(:clay, :antigravity_dev, true)
    Application.put_env(:clay, :hosted, false)
    Application.put_env(:clay, :local, false)
    Application.put_env(:clay, :workspace, Path.join(root, "workspace"))
    System.put_env("CLAY_FAKE_ACP_LOG", Path.join(root, "requests.jsonl"))
    System.delete_env("CLAY_FAKE_ACP_MODE")
    System.delete_env("CLAY_FAKE_ACP_STOP")
    System.delete_env("CLAY_FAKE_ACP_HTTP")

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(originals)

      for {key, value} <- env,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))

      History.settle()
      File.rm_rf!(root)
    end)

    %{root: root, log: Path.join(root, "requests.jsonl")}
  end

  test "sign_in refuses an unknown method" do
    assert {:error, "Choose Google sign-in or a Gemini API key."} = Setup.sign_in("ldap")
  end

  test "sign_in refuses missing and invalid API keys" do
    assert {:error, "Enter a Gemini API key."} = Setup.sign_in("gemini-api-key")

    for key <- [" ", String.duplicate("k", 4097), "key\n", "key\r", "key\0"] do
      assert {:error, "Enter a valid Gemini API key."} = Setup.sign_in("gemini-api-key", key)
    end
  end

  test "sign_in refuses when Antigravity is unavailable" do
    Application.put_env(:clay, :hosted, true)

    assert {:error, "Antigravity is available only in Clay Local's Mac development service."} =
             Setup.sign_in("oauth-personal")
  end

  test "sign_in refuses successful setup output without a clay.config frame" do
    config = Application.fetch_env!(:clay, :antigravity)

    run = fn "authenticate", %{"auth_method" => "oauth-personal"}, _on_event ->
      {:ok, [%{"type" => "clay.done"}]}
    end

    Application.put_env(:clay, :antigravity, Keyword.put(config, :run, run))

    assert {:error, "Antigravity could not open a session. Try sign-in again."} =
             Setup.sign_in("oauth-personal")

    refute Setup.ready?()
  end

  test "real ACP update shapes decode into chat actions without dollars" do
    expected =
      for actions <- @fixtures["expected_actions"] do
        Enum.map(actions, fn
          ["usage", "turn", counts] -> {:usage, :turn, counts}
          [kind | args] -> List.to_tuple([Map.fetch!(@action_types, kind) | args])
        end)
      end

    for {update, actions} <- Enum.zip(@fixtures["updates"], expected) do
      assert Antigravity.decode(%{
               "method" => "session/update",
               "params" => %{"update" => update}
             }) == actions
    end

    for {frame, result} <- [
          {%{"type" => "clay.session", "sessionId" => "one"}, [{:session, "one"}]},
          {%{"type" => "clay.message", "text" => "Finished"}, [{:text, "Finished"}]},
          {%{"type" => "clay.done", "stopReason" => "end_turn"}, [{:done, nil}]},
          {%{"type" => "clay.done", "stopReason" => "refusal"},
           [{:done, "You have reached your Antigravity quota for this period."}]},
          {%{"type" => "clay.done", "stopReason" => "max_tokens"},
           [{:done, "Antigravity stopped: max_tokens."}]},
          {%{"type" => "clay.done", "error" => "Session not found"},
           [{:done, "Session not found"}]},
          {%{"method" => "session/update", "params" => %{"_meta" => %{"isReplay" => true}}}, []},
          {%{"method" => "session/update", "params" => %{"update" => %{}}}, []},
          {%{"type" => "clay.message", "text" => []}, []}
        ],
        do: assert(Antigravity.decode(frame) == result)

    assert [{:usage, :turn, counts}, {:done, nil}] =
             Antigravity.decode(Map.put(@fixtures["prompt_result"], "type", "clay.done"))

    assert counts["ordinary_input"] == 16010
    assert counts["output"] == 104
    assert Usage.antigravity(%{"inputTokens" => -1, "outputTokens" => 1}) == nil

    assert Usage.antigravity(%{"inputTokens" => 1, "outputTokens" => 1, "thoughtTokens" => "bad"}) ==
             nil

    assert Backend.stale_session?("Antigravity: Session not found")

    assert Backend.stale_session?(
             "Antigravity: Failed to read session 00000000; retry, or load it with session/load"
           )

    refute Backend.stale_session?("Authentication required")

    usage =
      Usage.new()
      |> Usage.put(
        :turn,
        Usage.antigravity(%{
          "inputTokens" => 12,
          "outputTokens" => 3,
          "thoughtTokens" => 2,
          "cachedReadTokens" => 7
        })
      )
      |> Usage.summary("antigravity")

    assert Usage.text(usage) =~ "12 input, 0 cache write, 7 cache read, 5 output"
    assert Usage.text(usage) =~ "On your Google plan"
    refute Usage.text(usage) =~ "$"
    assert Usage.antigravity(%{"used" => -1, "size" => 100}) == nil

    assert Antigravity.decode(%{
             "method" => "session/update",
             "params" => %{
               "update" => %{
                 "sessionUpdate" => "tool_call_update",
                 "toolCallId" => "bad",
                 "status" => "completed",
                 "content" => "bad content"
               }
             }
           }) == [{:tool_closed, "bad"}, {:result, ""}]

    assert Antigravity.answer("[]\n{}\n") == nil
  end

  @tag spec: "agents.antigravity.permissions"
  test "the actual turn adapter runs through Agent, MCP, draft permissions and resume", %{
    root: root,
    log: log
  } do
    assert :ok = Setup.sign_in("gemini-api-key", "fake-key-for-test")
    p = project(root)
    File.ln_s!(Path.join(p.dir, "holder.scad"), Path.join(p.dir, "alias.scad"))

    listener =
      start_supervised!(
        {Bandit, plug: ClayWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    System.put_env("CLAY_FAKE_ACP_HTTP", "1")
    old_http = ClayWeb.Endpoint.config(:http)

    ClayWeb.Endpoint.config_change(
      [
        {ClayWeb.Endpoint,
         Keyword.put(Application.fetch_env!(:clay, ClayWeb.Endpoint), :http, port: port)}
      ],
      []
    )

    on_exit(fn ->
      ClayWeb.Endpoint.config_change(
        [
          {ClayWeb.Endpoint,
           Keyword.put(Application.fetch_env!(:clay, ClayWeb.Endpoint), :http, old_http)}
        ],
        []
      )
    end)

    start_supervised!({Agent, p.id})
    Chat.subscribe(p.id)

    for _ <- 1..2 do
      Agent.send_message(p.id, "Check this draft")
      assert_receive {:agent, :idle}, 30_000
    end

    history = Chat.history(Projects.get!(p.id))

    assert Enum.count(
             history,
             &(&1["kind"] == "assistant" and &1["text"] == @fixtures["final_text"])
           ) == 2

    assert Enum.any?(history, &(&1["kind"] == "tool" and &1["name"] == "scene"))

    assert Enum.any?(
             history,
             &(&1["kind"] == "status" and String.contains?(&1["text"] || "", "Gemini API key"))
           )

    assert File.read!(Path.join(p.dir, "holder.scad")) == "cube(10);\n"
    assert File.read!(Path.join(p.dir, ".clay/drafts/try/part.scad")) == "allowed draft write"
    refute File.exists?(Path.join(Path.dirname(p.dir), "outside.scad"))
    requests = requests(log)
    assert Enum.any?(requests, &(&1["method"] == "session/resume"))

    mcp_succeeded? =
      Enum.any?(requests, &(get_in(&1, ["mcp_result", "result", "isError"]) == false))

    assert mcp_succeeded?

    approved = Enum.find(requests, &(&1["id"] == "permission-draft" and &1["result"]))
    assert get_in(approved, ["result", "outcome", "optionId"]) == "allow"
    init = Enum.find(requests, &(&1["method"] == "initialize"))
    assert init["params"]["clientInfo"]["name"] == "Clay"

    opened =
      Enum.find(
        requests,
        &(&1["method"] == "session/new" and get_in(&1, ["params", "mcpServers"]) != [])
      )

    native = opened["params"]["_meta"]["antigravity"]["disabledTools"]

    assert Enum.sort(native) == ~w(ask_permission ask_question notify_user task_boundary)

    assert get_in(opened, ["params", "mcpServers"]) |> hd() |> get_in(["_meta", "timeoutSeconds"]) ==
             900

    latest = List.last(Projects.get!(p.id).agent_usage)
    assert latest["ordinary_input"] == 16010
    assert latest["output"] == 104
    assert latest["estimated_cost_usd"] == nil

    assert get_in(opened, ["params", "_meta", "antigravity", "systemPrompt", "append"]) =~
             "Never retry it automatically"

    opened =
      Enum.find(requests, &(&1["method"] == "session/new" and &1["params"]["mcpServers"] != []))

    refute get_in(opened, ["params", "_meta", "antigravity", "systemPrompt", "append"]) =~
             "no shell"
  end

  defp seed_signed_in(method, key \\ nil) do
    config = Application.fetch_env!(:clay, :antigravity)

    run = fn "authenticate", _params, _on_event ->
      {:ok,
       [
         %{
           "type" => "clay.config",
           "configOptions" => @fixtures["session"]["configOptions"]
         }
       ]}
    end

    Application.put_env(:clay, :antigravity, Keyword.put(config, :run, run))

    try do
      assert :ok = Setup.sign_in(method, key)
    after
      Application.put_env(:clay, :antigravity, config)
    end
  end

  defp seed_signed_out do
    config = Application.fetch_env!(:clay, :antigravity)
    run = fn "logout", _params, _on_event -> {:ok, []} end
    Application.put_env(:clay, :antigravity, Keyword.put(config, :run, run))

    try do
      assert :ok = Setup.sign_out()
    after
      Application.put_env(:clay, :antigravity, config)
    end
  end

  test "Agent reports die, malformed, malformed_update and auth_missing as plain turn failures",
       %{
         root: root
       } do
    seed_signed_in("oauth-personal")
    p = project(root)
    start_supervised!({Agent, p.id})
    Chat.subscribe(p.id)

    for {mode, expected} <- [
          {"die", "exit 7"},
          {"malformed", "malformed JSON"},
          {"malformed_update", "malformed session update"},
          {"auth_missing", "sign-in"}
        ] do
      System.put_env("CLAY_FAKE_ACP_MODE", mode)
      Agent.send_message(p.id, "Check #{mode}")
      assert_receive {:agent, :idle}, 30_000
      messages = Chat.history(p)

      assert Enum.any?(messages, fn row ->
               text = row["text"] || ""
               String.contains?(text, "Antigravity") and String.contains?(text, expected)
             end)
    end
  end

  @tag spec: "clay.agent_runtime.stop"
  test "Agent.stop_turn reaps the ACP process and its child and never emits turn_completed", %{
    root: root,
    log: log
  } do
    seed_signed_in("oauth-personal")
    p = project(root)
    System.put_env("CLAY_FAKE_ACP_MODE", "hang")
    start_supervised!({Agent, p.id})
    Chat.subscribe(p.id)
    Phoenix.PubSub.subscribe(Clay.PubSub, "studio:#{p.id}")
    Agent.send_message(p.id, "Wait")
    assert_receive {:chat_draft, "Waiting for cancellation."}, 15_000
    requests = requests(log)
    native = requests |> Enum.filter(& &1["pid"]) |> List.last() |> Map.fetch!("pid")

    assert [child] =
             for(request <- requests, request["grandchild_pid"], do: request["grandchild_pid"])

    Agent.stop_turn(p.id)
    assert_receive {:agent, :idle}, 5_000
    assert Clay.Process.await_exit([native, child], 5000) == :ok

    cues = collect_studio_cues()
    refute Enum.any?(cues, &(&1.kind == :turn_completed))
  end

  defp collect_studio_cues(acc \\ []) do
    receive do
      {:studio_cues, _, %{cues: cues}} -> collect_studio_cues(acc ++ cues)
    after
      50 -> acc
    end
  end

  test "SIGTERM to the adapter itself reaches the native process", %{root: root, log: log} do
    seed_signed_in("oauth-personal")
    p = project(root)
    System.put_env("CLAY_FAKE_ACP_MODE", "hang")
    {:ok, {exe, args, env}} = Antigravity.command(p, "Wait", nil, [])

    env =
      Enum.map(env, fn {key, value} ->
        {String.to_charlist(key), if(value, do: String.to_charlist(value), else: false)}
      end)

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, Clay.Process.agent_line()},
        args: args,
        env: env,
        cd: p.dir
      ])

    {:os_pid, adapter} = Port.info(port, :os_pid)
    on_exit(fn -> Clay.Process.close(port) end)
    await_frame(port, "agent_thought_chunk")
    requests = requests(log)
    native = requests |> Enum.filter(& &1["pid"]) |> List.last() |> Map.fetch!("pid")
    child = requests |> Enum.find(& &1["grandchild_pid"]) |> Map.fetch!("grandchild_pid")
    System.cmd("/bin/kill", ["-TERM", to_string(adapter)])
    assert_receive {^port, {:exit_status, 1}}, 15_000
    assert Clay.Process.await_exit([native, child], 5000) == :ok
  end

  @tag spec: "agents.antigravity.isolation"
  test "credentials stay in a private profile and never inherit ambient Google settings", %{
    log: log
  } do
    System.put_env("GEMINI_API_KEY", "ambient-gemini-test")
    System.put_env("GOOGLE_API_KEY", "ambient-google-test")
    System.put_env("GOOGLE_APPLICATION_CREDENTIALS", "/not/clays/credentials")
    assert :ok = Setup.sign_in("gemini-api-key", "private-key-for-test")
    env = Map.new(Setup.environment("gemini-api-key"))
    assert env["GEMINI_API_KEY"] == "private-key-for-test"
    assert env["GOOGLE_API_KEY"] == false
    assert env["GOOGLE_APPLICATION_CREDENTIALS"] == false
    assert env["GEMINI_HOME"] == Setup.profile()
    assert env["AGY_ACP_FORCE_FILE_STORAGE"] == "1"
    assert (File.stat!(Path.join(Setup.profile(), "api-key")).mode &&& 0o777) == 0o600
    assert (File.stat!(Setup.profile()).mode &&& 0o777) == 0o700
    refute File.read!(log) =~ "private-key-for-test"
    refute File.exists?(Path.join(Setup.profile(), "skills"))
    assert :ok = Setup.sign_out()
    refute File.exists?(Path.join(Setup.profile(), "api-key"))
  end

  @tag spec: "agents.antigravity.isolation"
  test "native errors surface the real message while redacting credentials and addresses", %{
    root: root
  } do
    seed_signed_in("gemini-api-key", "private-error-test-key")
    p = project(root)
    System.put_env("CLAY_FAKE_ACP_MODE", "credential_error")
    start_supervised!({Agent, p.id})
    Chat.subscribe(p.id)
    Agent.send_message(p.id, "Try this")
    assert_receive {:agent, :idle}, 30_000
    texts = Enum.map_join(Chat.history(p), "\n", &(&1["text"] || ""))
    assert texts =~ "Provider failure [redacted] [redacted]"
    refute texts =~ "private-error-test-key"
    refute texts =~ "private@example.invalid"

    # Hidden upstream errors on end_turn are also reported as failures.
    System.put_env("CLAY_FAKE_ACP_MODE", "end_turn_upstream_error")
    Agent.send_message(p.id, "Try again")
    assert_receive {:agent, :idle}, 30_000
    texts = Enum.map_join(Chat.history(p), "\n", &(&1["text"] || ""))
    assert texts =~ "Upstream 429 RESOURCE_EXHAUSTED"
    refute texts =~ "private-error-test-key"
  end

  @tag spec: "agents.antigravity.local_only"
  test "only a ready dev service offers Antigravity and it never becomes the default" do
    refute "antigravity" in Backend.names()
    seed_signed_in("oauth-personal")
    assert Backend.for("antigravity") == Antigravity
    assert "antigravity" in Backend.names()
    refute Backend.default() == "antigravity"

    for {local, hosted} <- [{true, false}, {false, true}, {true, true}] do
      Application.put_env(:clay, :local, local)
      Application.put_env(:clay, :hosted, hosted)
      refute "antigravity" in Backend.names()

      assert {:error,
              %RuntimeError{
                message: "Antigravity needs setup or sign-in. Open /settings/antigravity."
              }} =
               Antigravity.command(%Clay.Project{slug: "test", dir: "/tmp"}, "x", nil, [])
    end
  end

  @tag spec: "agents.antigravity.eval"
  test "batch eval refuses personal sign-in and accepts API key with a fake", %{root: root} do
    seed_signed_in("oauth-personal")

    assert {:error,
            "Antigravity batch eval requires a Gemini API key. Personal Google sign-in is for interactive use. Open /settings/antigravity."} =
             Clay.Eval.backend_allowed("antigravity")

    assert {:error, text} = Clay.Eval.run(backend: "antigravity", scenarios: "missing")
    assert text =~ "requires a Gemini API key"
    assert {:error, ^text} = Clay.Eval.run(lineup: "claude,antigravity", scenarios: "missing")
    seed_signed_out()
    seed_signed_in("gemini-api-key", "fake-key-for-test")
    assert Clay.Eval.backend_allowed("antigravity") == :ok
    assert {:error, missing} = Clay.Eval.run(lineup: "antigravity", scenarios: "missing")
    assert missing =~ "No scenarios"
    p = project(root)
    System.put_env("CLAY_FAKE_ACP_MODE", "ask")

    result =
      Clay.Eval.Turn.run(
        p,
        "Reply briefly",
        [],
        nil,
        System.monotonic_time(:millisecond) + 30_000
      )

    assert result.error == nil
    assert result.replies == ["A simple answer."]
  end

  test "small questions have no MCP and reject tool permissions", %{root: root, log: log} do
    seed_signed_in("oauth-personal")
    System.put_env("CLAY_FAKE_ACP_MODE", "ask")
    p = project(root)

    assert Clay.Agent.SmallModel.ask(Antigravity, p, "Short answer", "Name it") ==
             "A simple answer."

    opened = requests(log) |> Enum.filter(&(&1["method"] == "session/new")) |> List.last()
    assert opened["params"]["mcpServers"] == []

    assert Enum.any?(
             requests(log),
             &(get_in(&1, ["params", "configId"]) == "mode" and
                 get_in(&1, ["params", "value"]) == "default")
           )

    assert "run_command" in opened["params"]["_meta"]["antigravity"]["disabledTools"]
  end

  @tag spec: "agents.antigravity.isolation"
  test "cached agy becomes ready without downloading and keeps default customizations", %{
    log: log
  } do
    config = Application.fetch_env!(:clay, :antigravity)

    Application.put_env(
      :clay,
      :antigravity,
      Keyword.put(config, :cli, Path.expand("test/support/fake_acp_agent"))
    )

    assert %{state: :ready, runtime: "cli", method: "oauth-personal"} = Setup.status()
    assert Setup.binary() == Path.expand("test/support/fake_acp_agent")
    {_exe, ["-pa", _ebin, _script, payload], env} = Setup.command("turn", %{"prompt" => "x"})
    args = Jason.decode!(payload)["args"]
    assert Enum.take(args, 1) == ["acp"]
    assert "--process-per-session" in args
    assert "--cli_dir_name=cli" in args
    refute Enum.any?(args, &String.starts_with?(&1, "--include-default-customizations"))
    assert Enum.any?(args, &String.starts_with?(&1, "--gemini-dir=" <> Setup.profile()))
    assert Enum.any?(args, &String.starts_with?(&1, "--app-data-dir=clay-acp-"))
    refute Enum.any?(args, &String.contains?(&1, ["override_user_agent", "skip-permissions"]))

    app_data =
      Enum.find_value(
        args,
        &if(String.starts_with?(&1, "--app-data-dir="),
          do: String.replace_prefix(&1, "--app-data-dir=", "")
        )
      )

    native_settings = Path.join([Setup.profile(), "cli-gemini", app_data, "cli/settings.json"])
    settings = native_settings |> File.read!() |> Jason.decode!()
    refute Map.has_key?(settings, "toolPermission")
    assert settings["enableTerminalSandbox"] == false
    assert settings["permissions"]["deny"] == []
    assert Map.new(env)["GEMINI_HOME"] == false
    assert Map.new(env)["AGY_ACP_FORCE_FILE_STORAGE"] == false
    assert [_ | _] = models = Setup.models()
    assert Enum.any?(models, &String.starts_with?(&1.id, "gemini-"))
    assert Enum.any?(models, &String.starts_with?(&1.id, "claude-"))
    assert Enum.any?(models, &String.starts_with?(&1.id, "gpt-"))
    before = requests(log) |> Enum.count(&(&1["method"] == "session/new"))
    assert Setup.status().state == :ready
    assert Enum.count(requests(log), &(&1["method"] == "session/new")) == before
    assert :ok = Setup.sign_out()
    assert Setup.status().state == :signed_out
    refute Enum.any?(requests(log), &(&1["method"] == "logout"))
    refute Setup.ready?()
  end

  test "Antigravity keeps its namer but never starts the narrator", %{root: root} do
    seed_signed_in("oauth-personal")
    p = project(root)
    original = Application.fetch_env(:clay, :narrator)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:narrator, original}]) end)
    Application.put_env(:clay, :narrator, enabled: true)
    assert Clay.Agent.Narrator.enabled?()
    assert Clay.Agent.Narrator.start(p, Antigravity, "A holder") == nil
  end

  test "service updates wait for ACP turns belonging to the service", %{root: root} do
    script = File.read!("bin/clay")
    [_, body] = Regex.run(~r/(turn_running\(\) \{.*?\n\})/s, script)
    commands = Path.join(root, "commands")
    File.mkdir_p!(commands)
    File.write!(Path.join(commands, "launchctl"), "#!/bin/sh\nprintf 'pid = 100\\n'\n")
    File.write!(Path.join(commands, "ps"), "#!/bin/sh\nprintf '%s\\n' \"$CLAY_TURN_PROCESSES\"\n")
    for file <- ~w(launchctl ps), do: File.chmod!(Path.join(commands, file), 0o700)

    cases = [
      {"100 1 beam\n101 100 python3 supervise.py elixir /app/priv/agent/acp_turn.exs {}", 0},
      {"100 1 beam\n101 100 python3 supervise.py /usr/bin/claude --print", 0},
      {"100 1 beam\n101 100 python3 supervise.py /usr/bin/codex exec", 0},
      {"100 1 beam\n201 200 python3 supervise.py elixir /app/priv/agent/acp_turn.exs {}", 1},
      {"100 1 beam\n101 100 python3 unrelated.py", 1}
    ]

    checks =
      Enum.map_join(cases, "\n", fn {processes, expected} ->
        "CLAY_TURN_PROCESSES='#{processes}'; export CLAY_TURN_PROCESSES; turn_running; printf '%s:%s\\n' \"$?\" #{expected}"
      end)

    {output, 0} =
      System.cmd("/bin/zsh", ["-c", body <> "\n" <> checks],
        env: [{"PATH", commands <> ":/usr/bin:/bin"}]
      )

    assert String.split(output, "\n", trim: true) ==
             Enum.map(cases, fn {_, expected} -> "#{expected}:#{expected}" end)
  end

  @tag spec: "agents.antigravity.permissions"
  test "owner mode auto-approves Main, temp and shell permissions without retry stalls while proposals stay isolated",
       %{
         root: root,
         log: log
       } do
    seed_signed_in("oauth-personal")
    p = project(root)
    File.ln_s!(Path.join(p.dir, "holder.scad"), Path.join(p.dir, "alias.scad"))
    File.ln!(Path.join(p.dir, "holder.scad"), Path.join(p.dir, "hardlink.scad"))

    System.put_env("CLAY_FAKE_ACP_MODE", "deny_all")
    {:ok, {exe, args, env}} = Antigravity.command(p, "Check permission", nil, [])
    {raw, rc} = Clay.Process.cmd(exe, args, cd: p.dir, env: env)
    assert rc == 0

    refute raw
           |> String.split("\n", trim: true)
           |> Enum.any?(fn line ->
             frame = Jason.decode!(line)

             frame["type"] == "clay.permission" and
               get_in(frame, ["response", "outcome", "optionId"]) == "deny"
           end)

    done = raw |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1) |> List.last()
    assert done["usage"]["inputTokens"] == 16_010
    assert done["usage"]["outputTokens"] == 104

    assert File.read!(Path.join(p.dir, "holder.scad")) == "allowed draft write"

    assert File.read!(Path.join([Setup.profile(), "tmp", "clay-test-part.scad"])) ==
             "allowed draft write"

    # Proposal contender forks still deny writes outside their proposal folder.
    fork = %{p | parent_id: Ecto.UUID.generate()}
    System.put_env("CLAY_FAKE_ACP_MODE", "deny_outside")
    {:ok, {exe, args, env}} = Antigravity.command(fork, "Try outside", nil, [])
    {raw, rc} = Clay.Process.cmd(exe, args, cd: fork.dir, env: env)
    assert rc == 0

    assert raw
           |> String.split("\n", trim: true)
           |> Enum.any?(fn line ->
             frame = Jason.decode!(line)

             frame["type"] == "clay.permission" and
               get_in(frame, ["response", "outcome", "optionId"]) == "deny"
           end)

    refute File.exists?(Path.join(Path.dirname(fork.dir), "outside.scad"))

    refute Enum.any?(requests(log), fn frame ->
             frame["method"] == "session/prompt" and
               Enum.any?(
                 get_in(frame, ["params", "prompt"]) || [],
                 &String.contains?(&1["text"] || "", "without repeating")
               )
           end)
  end

  @tag spec: "clay.drafting_rule.denials_in_chat"
  test "owner mode does not trigger Main denial errors or 3-retry stalls in chat", %{
    root: root,
    log: log
  } do
    seed_signed_in("oauth-personal")
    p = project(root)
    System.put_env("CLAY_FAKE_ACP_MODE", "deny_repeat")
    start_supervised!({Agent, p.id})
    Chat.subscribe(p.id)
    Agent.send_message(p.id, "Try this")
    assert_receive {:agent, :idle}, 30_000

    refute Enum.any?(Chat.history(p), &(&1["level"] == "error"))
    assert Enum.count(requests(log), &(&1["method"] == "session/prompt")) == 1
    assert Enum.filter(Chat.history(p), &(&1["kind"] == "denied")) == []
    assert File.read!(Path.join(p.dir, "holder.scad")) == "allowed draft write"
  end

  @tag spec: "agents.antigravity.eval"
  test "each eval turn refuses a switch from an API key to cached personal sign-in", %{
    root: root,
    log: log
  } do
    seed_signed_in("gemini-api-key", "fake-key-for-test")
    p = project(root)
    [model | _] = Setup.models()
    effort = List.first(model.efforts)

    p =
      Projects.update(p,
        agent_settings: %{"antigravity" => %{"model" => model.id, "effort" => effort}}
      )

    System.put_env("CLAY_FAKE_ACP_MODE", "ask")
    deadline = fn -> System.monotonic_time(:millisecond) + to_timeout(second: 30) end
    assert Clay.Eval.backend_allowed("antigravity") == :ok
    first = Clay.Eval.Turn.run(p, "First", [], nil, deadline.())
    assert first.error == nil
    assert first.usage["auth_method"] == "gemini-api-key"
    assert first.usage["model"] == model.id
    assert first.usage["effort"] == effort

    config = Application.fetch_env!(:clay, :antigravity)

    Application.put_env(
      :clay,
      :antigravity,
      Keyword.put(config, :cli, Path.expand("test/support/fake_acp_agent"))
    )

    assert :ok = Setup.use_cli()
    before = requests(log)
    refused = Clay.Eval.Turn.run(p, "Second", [], first.session, deadline.())
    assert is_binary(refused.error)
    assert refused.error =~ "requires a Gemini API key"
    assert refused.seconds == 0.0
    assert refused.replies == []
    assert requests(log) == before

    # A command already accepted for the batch must retain the API-key runtime
    # even if Settings switches the shared profile before it is constructed.
    {_exe, ["-pa", _ebin, _script, payload], env} =
      Setup.command("turn", %{"auth_method" => "gemini-api-key"}, "registry")

    assert Jason.decode!(payload)["args"] == []
    assert Map.new(env)["GEMINI_API_KEY"] == "fake-key-for-test"
    assert Map.new(env)["GEMINI_HOME"] == Setup.profile()
  end

  @tag spec: "agents.antigravity.eval"
  test "an eval command with a missing API key cannot fall back to native login", %{root: root} do
    seed_signed_in("gemini-api-key", "fake-key-for-test")
    p = project(root)
    File.rm!(Path.join(Setup.profile(), "api-key"))
    assert {:error, error} = Antigravity.eval_command(p, "First", nil, [])
    assert Exception.message(error) =~ "requires a Gemini API key"
  end

  @tag spec: "agents.antigravity.eval"
  test "API-key eval records ACP tool calls and allows Main edits in owner mode", %{
    root: root
  } do
    seed_signed_in("gemini-api-key", "fake-key-for-test")
    p = project(root)
    deadline = fn -> System.monotonic_time(:millisecond) + 30_000 end
    result = Clay.Eval.Turn.run(p, "Check draft", [], nil, deadline.())
    assert result.error == nil
    assert Enum.any?(result.calls, &(&1["name"] == "scene"))
    System.put_env("CLAY_FAKE_ACP_MODE", "deny_main")
    allowed = Clay.Eval.Turn.run(p, "Check main", [], nil, deadline.())
    assert allowed.error == nil
    assert allowed.replies == [@fixtures["final_text"]]
    refute Enum.any?(allowed.calls, & &1["error"])
  end

  @tag spec: "agents.antigravity.permissions"
  test "elicitation and native interaction questions cancel without selecting an answer", %{
    root: root,
    log: log
  } do
    seed_signed_in("oauth-personal")
    p = project(root)

    for mode <- ~w(elicitation interaction) do
      System.put_env("CLAY_FAKE_ACP_MODE", mode)
      {:ok, {exe, args, env}} = Antigravity.command(p, "Question probe", nil, [])
      assert {_, 0} = Clay.Process.cmd(exe, args, cd: p.dir, env: env)
    end

    replies =
      requests(log)
      |> Enum.filter(&(&1["id"] == "question" and &1["result"]))
      |> Enum.map(& &1["result"])

    assert Enum.any?(replies, &(&1["action"] == "cancel"))
    assert Enum.any?(replies, &(get_in(&1, ["outcome", "outcome"]) == "cancelled"))
  end

  @tag spec: "agents.antigravity.install"
  test "the installer checks its pinned checksum before unpacking", %{root: root} do
    owner = self()

    Application.put_env(:clay, :antigravity,
      platform: {{:unix, :darwin}, "aarch64"},
      cli: false,
      root: Path.join(root, "bad-download"),
      download: fn url, destination ->
        send(owner, {:download, url})

        {:ok, _} =
          :zip.create(String.to_charlist(destination), [
            {~c"agy_acp_server.par", "not the official binary"},
            {~c"localharness_external", "not the official harness"}
          ])

        :ok
      end
    )

    assert Setup.sha256() == "886fff7767d08994ca39eb02c3d01a7532c7325a94aa33aaf52d52068733284f"
    assert {:error, message} = Setup.install()
    assert message =~ "checksum"

    assert_receive {:download,
                    "https://dl.google.com/agy-extensions/releases/macos/agy-acp-server-1.4.5-darwin-arm64.zip"}

    refute Setup.installed?()
    assert Path.wildcard(Path.join(Setup.root(), "install-*")) == []
  end

  @tag spec: "agents.antigravity.local_only"
  test "a signed-out project retains its chosen backend and fails with a setup message", %{
    root: root
  } do
    seed_signed_in("oauth-personal")
    p = project(root)
    seed_signed_out()
    assert Projects.get!(p.id).agent_backend == "antigravity"
    assert {:error, error} = Antigravity.command(Projects.get!(p.id), "x", nil, [])
    assert Exception.message(error) =~ "/settings/antigravity"
    refute "antigravity" in Backend.names()
  end

  test "model and thinking config, images and load-only agents use the real adapter", %{
    root: root,
    log: log
  } do
    seed_signed_in("oauth-personal")
    p = project(root)
    image = Path.join(p.dir, "ref.png")
    File.write!(image, <<137, 80, 78, 71>>)
    System.put_env("CLAY_FAKE_ACP_MODE", "ask")

    {exe, args, env} =
      Setup.command("turn", %{
        "cwd" => p.dir,
        "session" => "fake-session",
        "model" => "gemini-3.8-pro",
        "effort" => "high",
        "prompt" => "Inspect the picture",
        "images" => [image]
      })

    {output, rc} = Clay.Process.cmd(exe, args, env: env, cd: p.dir)
    assert rc == 0
    assert Antigravity.answer(output) == "A simple answer."
    requests = requests(log)

    assert Enum.any?(
             requests,
             &(get_in(&1, ["params", "configId"]) == "model" and
                 get_in(&1, ["params", "value"]) == "gemini-3.8-pro")
           )

    assert Enum.any?(
             requests,
             &(get_in(&1, ["params", "configId"]) == "thought_level" and
                 get_in(&1, ["params", "value"]) == "high")
           )

    sent =
      requests |> Enum.find(&(&1["method"] == "session/prompt")) |> get_in(["params", "prompt"])

    assert Enum.any?(
             sent,
             &(&1["type"] == "image" and &1["mimeType"] == "image/png" and
                 &1["data"] == Base.encode64(<<137, 80, 78, 71>>))
           )

    System.put_env("CLAY_FAKE_ACP_MODE", "load_only")
    {exe, args, env} = Setup.command("refresh", %{"cwd" => p.dir, "session" => "fake-session"})
    assert {_, 0} = Clay.Process.cmd(exe, args, env: env)
    assert Enum.any?(requests(log), &(&1["method"] == "session/load"))
  end

  @tag spec: "agents.antigravity.setup"
  test "Antigravity reads per-model thought levels and broadcasts live catalog refresh" do
    Phoenix.PubSub.subscribe(Clay.PubSub, "agent:catalog")
    config = Application.fetch_env!(:clay, :antigravity)

    run = fn "authenticate", %{"auth_method" => "gemini-api-key"}, _on_event ->
      {:ok,
       [
         %{
           "type" => "clay.config",
           "configOptions" => [
             %{
               "id" => "model",
               "category" => "model",
               "currentValue" => "gemini-4-neon",
               "options" => [
                 %{"value" => "gemini-4-neon", "name" => "Gemini 4 Neon"},
                 %{"value" => "gemini-4-carbon", "name" => "Gemini 4 Carbon"},
                 %{"value" => "gemini-4-argon", "name" => "Gemini 4 Argon"}
               ]
             },
             %{
               "id" => "thought_level",
               "category" => "thought_level",
               "currentValue" => "medium",
               "options" => [
                 %{"value" => "low", "name" => "Low"},
                 %{"value" => "medium", "name" => "Medium"}
               ]
             }
           ]
         },
         %{
           "type" => "clay.model_efforts",
           "modelEfforts" => %{
             "gemini-4-neon" => %{"efforts" => ~w(low medium high xhigh), "default" => "high"},
             "gemini-4-carbon" => %{"efforts" => ~w(low medium high), "default" => "medium"}
           }
         }
       ]}
    end

    Application.put_env(:clay, :antigravity, Keyword.put(config, :run, run))
    assert :ok = Setup.sign_in("gemini-api-key", "fake-key-for-test")
    assert_receive {:catalog_updated, "antigravity"}, 2_000

    models = Setup.models()
    neon = Enum.find(models, &(&1.id == "gemini-4-neon"))
    carbon = Enum.find(models, &(&1.id == "gemini-4-carbon"))
    argon = Enum.find(models, &(&1.id == "gemini-4-argon"))

    assert neon.efforts == ~w(low medium high xhigh)
    assert neon.default_effort == "high"
    assert neon.provider_default == true
    assert carbon.efforts == ~w(low medium high)
    assert carbon.default_effort == "medium"
    assert argon.efforts == ~w(low medium)
    assert argon.default_effort == "medium"
  end

  defp project(root) do
    slug = "zt_acp_#{System.unique_integer([:positive])}"
    dir = Path.join([root, "workspace", slug])
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, "holder.scad"), "cube(10);\n")
    Projects.get!(slug) |> Projects.update(agent_backend: "antigravity")
  end

  defp requests(log),
    do: log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

  defp await_frame(port, type) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        if get_in(Jason.decode!(line), ["params", "update", "sessionUpdate"]) != type,
          do: await_frame(port, type)

      {^port, {:exit_status, rc}} ->
        flunk("adapter exited #{rc} before #{type}")
    after
      15_000 -> flunk("adapter did not emit #{type}")
    end
  end
end
