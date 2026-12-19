defmodule Clay.Agent.BackendsTest do
  # shared: application config claude_sidecar, claude_transport, hosted, local and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.{Project, Scene}
  alias Clay.Agent.{Claude, Codex}
  alias Clay.Agent.Codex.ChatGPTPlan
  alias Clay.Workpad.Drafts

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-backends-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    File.mkdir_p!(Path.join(dir, "parts"))
    File.write!(Path.join(dir, "box.scad"), "cube(10);\n")

    File.write!(
      Path.join(dir, "parts/lid.scad"),
      "include <common.scad>\ninclude <MiniLib/std.scad>\ninclude <../.clay/clay.scad>\ncube(width);\nimport(\"shape.stl\");\n"
    )

    File.write!(Path.join(dir, "parts/common.scad"), "width = 5;\nuse <missing.scad>\n")
    File.write!(Path.join(dir, "parts/shape.stl"), "mesh input")

    project = %Project{
      dir: dir,
      slug: "zt_backend_#{System.unique_integer([:positive])}",
      main: "box.scad"
    }

    :ok =
      Scene.save(
        project,
        Scene.from_map(%{
          "objects" => [
            %{
              "id" => "lid",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "parts/lid.scad"}
            }
          ]
        })
      )

    hosted = Application.fetch_env(:clay, :hosted)
    local = Application.fetch_env(:clay, :local)
    Application.put_env(:clay, :hosted, false)
    Application.put_env(:clay, :local, false)

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(%{hosted: hosted, local: local})
      Clay.TestTasks.settle_and_rm_rf!(dir)
    end)

    %{project: project}
  end

  @tag spec: "clay.drafting_rule.cli_refuses_main_writes"
  test "main_files names root sources, absent scene, subfolder source and transitive includes", %{
    project: p
  } do
    File.rm!(Scene.path(p))
    p = %{p | main: "parts/lid.scad"}

    assert Drafts.main_files(p) == [
             ".clay/scene.json",
             "box.scad",
             "parts/common.scad",
             "parts/lid.scad",
             "parts/missing.scad",
             "parts/shape.stl"
           ]

    assert Drafts.main_hashes(p)[".clay/scene.json"] == "missing"

    File.mkdir_p!(Path.join(p.dir, "parts/MiniLib"))
    File.write!(Path.join(p.dir, "parts/MiniLib/std.scad"), "module own_shape() { cube(3); }\n")
    assert "parts/MiniLib/std.scad" in Drafts.main_files(p)
  end

  @tag spec: "clay.drafting_rule.turn_end_check"
  test "an unsafe drafts directory cannot redirect the baseline write", %{project: p} do
    outside = p.dir <> "-outside"
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    File.ln_s!(outside, Project.path(p, "drafts"))

    assert {:error, "Draft files must stay inside the project, without symlinks."} =
             Drafts.save_main(p)

    refute File.exists?(Path.join(outside, "main.json"))
  end

  @tag spec: "clay.drafting_rule.turn_end_check"
  test "main hashes track changed and new files and save an explicit baseline", %{project: p} do
    before = Drafts.main_hashes(p)
    assert :ok = Drafts.save_main(p)
    assert Jason.decode!(File.read!(Project.path(p, "drafts/main.json"))) == before
    File.write!(Path.join(p.dir, "parts/common.scad"), "width = 6;\n")
    File.write!(Path.join(p.dir, "new.scad"), "sphere(2);\n")
    after_hashes = Drafts.main_hashes(p)
    refute after_hashes["parts/common.scad"] == before["parts/common.scad"]
    assert after_hashes["new.scad"]
    assert after_hashes["box.scad"] == before["box.scad"]
  end

  @tag spec: "clay.agent_runtime.identity"
  test "Claude identifies Clay and denies interactive permission prompts", %{project: p} do
    assert {:ok, {_exe, args, env}} = Claude.command(p, "Hello", nil, [])
    assert after_flag(args, "--permission-prompts") == "none"

    assert {"CLAUDE_AGENT_SDK_CLIENT_APP", "clay/" <> version} =
             List.keyfind(env, "CLAUDE_AGENT_SDK_CLIENT_APP", 0)

    assert version == to_string(Application.spec(:clay, :vsn))
  end

  @tag spec: "clay.agent_runtime.web_reads"
  test "agents read the web on Local only: Claude without asking on Local, omitted on hosted, Codex with search on",
       %{
         project: p
       } do
    web = ~w(WebFetch WebSearch)
    assert {:ok, {_exe, args, _env}} = Claude.command(p, "Hello", nil, [])
    assert web -- String.split(after_flag(args, "--allowedTools")) == []

    Application.put_env(:clay, :local, true)
    assert {:ok, {_exe, local_args, _env}} = Claude.command(p, "Hello", nil, [])
    assert web -- String.split(after_flag(local_args, "--allowedTools")) == []
    Application.put_env(:clay, :local, false)

    Application.put_env(:clay, :hosted, true)
    assert {:ok, {_exe, hosted_args, _env}} = Claude.command(p, "Hello", nil, [])
    hosted_tools = String.split(after_flag(hosted_args, "--allowedTools"))
    refute "WebFetch" in hosted_tools
    refute "WebSearch" in hosted_tools
    Application.put_env(:clay, :hosted, false)

    Application.put_env(:clay, :claude_transport, :sdk)
    on_exit(fn -> Application.put_env(:clay, :claude_transport, :cli) end)
    assert {:ok, {_, _, _, %{input: [%{options: options}]}}} = Claude.command(p, "Hello", nil, [])
    assert options.permissionMode == "bypassPermissions"
    assert options.allowDangerouslySkipPermissions == true

    {_exe, codex, _env} = Codex.build(p, "Hello", nil, [], [])
    {plan, _env} = ChatGPTPlan.prepare(p, "fake-access-token")

    for args <- [codex, plan],
        do: refute(Enum.any?(args, &String.starts_with?(&1, "web_search")))
  end

  @tag spec: "clay.agent_runtime.mcp_timeout"
  test "Claude MCP config sets a per-server and idle timeout matching Clay's tool limit", %{
    project: p
  } do
    assert {:ok, {_exe, args, env}} = Claude.command(p, "Export it", nil, [])
    config = Jason.decode!(after_flag(args, "--mcp-config"))
    assert config["mcpServers"]["clay"]["timeout"] == 900_000
    assert List.keyfind(env, "MCP_TOOL_TIMEOUT", 0) == {"MCP_TOOL_TIMEOUT", "900000"}

    assert List.keyfind(env, "CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", 0) ==
             {"CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", "900000"}

    Application.put_env(:clay, :claude_transport, :sdk)
    on_exit(fn -> Application.put_env(:clay, :claude_transport, :cli) end)

    assert {:ok, {_node, [_script], sdk_env, %{input: [%{options: options}]}}} =
             Claude.command(p, "Export it", nil, [])

    assert options.mcpServers.clay.timeout == 900_000

    assert List.keyfind(sdk_env, "CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", 0) ==
             {"CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", "900000"}
  end

  @tag spec: [
         "clay.drafting_rule.cli_refuses_main_writes",
         "clay.drafting_rule.sandbox_leaves_the_rest"
       ]
  test "Claude leaves Main writable in owner mode and isolates proposal forks with network open",
       %{project: p} do
    proposal = %{p | parent_id: Ecto.UUID.generate()}

    for session <- [nil, "old-session"] do
      assert {:ok, {_exe, args, _env}} = Claude.command(p, "Make a lid", session, [])
      refute "--disallowedTools" in args
      refute "--settings" in args
      if session, do: assert(after_flag(args, "--resume") == session)

      assert {:ok, {_exe, fork_args, _env}} = Claude.command(proposal, "Make a lid", session, [])
      refute "--disallowedTools" in fork_args
      decoded = Jason.decode!(after_flag(fork_args, "--settings"))
      assert decoded["permissions"]["blockWritesOutsideWorkingDirectories"]
      settings = decoded["sandbox"]
      assert settings["enabled"]
      refute settings["allowUnsandboxedCommands"]
      assert settings["filesystem"]["denyWrite"] == []

      assert Path.join(Path.expand(proposal.dir), ".clay/tmp") in settings["filesystem"][
               "allowWrite"
             ]

      assert settings["network"]["allowedDomains"] == ["*"]
      assert settings["network"]["allowAllUnixSockets"]
      assert settings["network"]["allowLocalBinding"]
      assert settings["network"]["allowMachLookup"] == ["com.apple.SystemConfiguration.configd"]
      if session, do: assert(after_flag(fork_args, "--resume") == session)
    end
  end

  describe "Claude on the Agent SDK" do
    setup do
      Application.put_env(:clay, :claude_transport, :sdk)
      on_exit(fn -> Application.put_env(:clay, :claude_transport, :cli) end)
    end

    @tag spec: ["clay.agent_runtime.claude_sdk_launch", "clay.drafting_rule.sdk_asks_per_call"]
    test "the sidecar gets the person's settings and SDK options and holds the prompt; Main has no deny rule",
         %{
           project: p
         } do
      for session <- [nil, "old-session"] do
        assert {:ok, {node, [script], env, extra}} = Claude.command(p, "Make a lid", session, [])
        assert Path.basename(node) == "node"
        assert script =~ "priv/agent/claude_sdk/turn.mjs"

        assert [
                 %{
                   clay: "start",
                   options: options,
                   message: message,
                   guard: false,
                   check_settings: false
                 }
               ] =
                 extra.input

        assert %{type: "user", message: %{content: [%{text: "Make a lid" <> _}]}} = message

        assert options.settingSources == ["user", "project", "local"]
        refute Map.has_key?(options, :strictMcpConfig)
        assert options.permissionMode == "bypassPermissions"
        assert options.allowDangerouslySkipPermissions == true
        assert options.disallowedTools == ["AskUserQuestion"]
        assert options.systemPrompt.preset == "claude_code"
        assert options.systemPrompt.append == Clay.Agent.Prompt.system(p)
        assert options.mcpServers.clay.headers == %{"Authorization" => "Bearer ${CLAY_MCP_TOKEN}"}
        assert options[:resume] == session

        if session,
          do: assert(options.model == "default"),
          else: refute(Map.has_key?(options, :model))

        assert extra.passed == %{model: options[:model], effort: options[:effort]}
        assert extra.settings == :bypass
        refute Map.has_key?(options, :settings)

        {"CLAY_MCP_TOKEN", token} = List.keyfind(env, "CLAY_MCP_TOKEN", 0)
        refute Jason.encode!(extra.input) =~ token

        refute List.keyfind(env, "CLAUDE_CODE_DISABLE_AUTO_MEMORY", 0)

        assert List.keyfind(env, "CLAUDE_CODE_ENTRYPOINT", 0) == {"CLAUDE_CODE_ENTRYPOINT", false}
      end

      proposal = %{p | parent_id: Ecto.UUID.generate()}

      assert {:ok, {_, _, _, %{input: [%{guard: true}]}}} =
               Claude.command(proposal, "Hi", nil, [])
    end

    @tag spec: "clay.agent_runtime.claude_sdk_effort"
    test "the chosen effort always goes by name", %{project: p} do
      p = %{
        p
        | agent_settings: %{"claude" => %{"model" => "claude-haiku-5-5", "effort" => "low"}}
      }

      assert {:ok, {_, _, _, %{input: [%{options: options}]}}} = Claude.command(p, "Hi", nil, [])
      assert {options.model, options.effort} == {"claude-haiku-5-5", "low"}

      p = %{p | agent_settings: %{}}
      assert {:ok, {_, _, _, %{input: [%{options: options}]}}} = Claude.command(p, "Hi", nil, [])
      assert options.effort == Clay.Agent.Catalog.effective_choice(p, "claude", nil).effort
    end

    @tag spec: "clay.agent_runtime.claude_sdk_missing"
    test "a missing node or SDK fails the turn with the fix", %{project: p} do
      Application.put_env(:clay, :node, "clay-no-such-node")
      assert {:error, error} = Claude.command(p, "Hi", nil, [])
      assert Exception.message(error) =~ "Node.js"
      Application.delete_env(:clay, :node)

      Application.put_env(:clay, :claude_sidecar, Path.join(p.dir, "missing/turn.mjs"))
      on_exit(fn -> Application.delete_env(:clay, :claude_sidecar) end)
      assert {:error, error} = Claude.command(p, "Hi", nil, [])
      assert Exception.message(error) =~ "make agent-sdk"
    end

    @tag spec: "clay.drafting_rule.claude_asks_per_call"
    test "Clay answers Claude's questions: open in owner mode, flagged removals and draft rules when hosted",
         %{
           project: p
         } do
      # Owner mode allows direct Main writes without refusal.
      assert {%{behavior: "allow"}, {:allow, _}} =
               Claude.permission(p, %{
                 "id" => "r0",
                 "tool_name" => "Write",
                 "tool_input" => %{"file_path" => Path.join(p.dir, "box.scad")},
                 "tool_use_id" => "t0"
               })

      Application.put_env(:clay, :hosted, true)

      for {tool, input, extra, behavior, words} <- [
            {"Bash", %{"command" => ~s(rm -rf "$OUT"/*)},
             %{"decision_reason" => "Dangerous rm operation not ruled out"}, "deny", "removal"},
            {"Bash", %{"command" => "rm -rf build"}, %{"default_to_no" => true}, "deny",
             "removal"},
            {"Bash", %{"command" => "echo hi > notes.txt"}, %{}, "allow", nil},
            {"Bash", %{"command" => "cat box.scad > box.scad.bak && mv box.scad.bak box.scad"},
             %{}, "deny", "box.scad"},
            {"Write", %{"file_path" => Path.join(p.dir, "box.scad")}, %{}, "deny", "open_draft"},
            {"Write", %{"file_path" => Path.join(p.dir, ".clay/drafts/d1/box.scad")}, %{},
             "allow", nil},
            {"WebFetch", %{"url" => "https://example.com"}, %{}, "allow", nil},
            {"WebSearch", %{"query" => "domino tile size"}, %{"agent_id" => "a1"}, "allow", nil},
            {"mcp__other__tool", %{}, %{}, "allow", nil},
            {"Agent", %{"prompt" => "Measure the lid"}, %{}, "allow", nil},
            {"Write", %{"file_path" => Path.join(p.dir, "box.scad")}, %{"id" => "hook:t1"},
             "deny", "open_draft"}
          ] do
        request =
          Map.merge(
            %{"id" => "r1", "tool_name" => tool, "tool_input" => input, "tool_use_id" => "t1"},
            extra
          )

        id = request["id"]
        assert {line, decision} = Claude.permission(p, request)
        assert %{clay: "permission", id: ^id, behavior: ^behavior} = line, inspect(input)
        assert elem(decision, 0) == String.to_existing_atom(behavior)
        if words, do: assert(line.message =~ words, inspect(input))
      end
    end

    test "hosted Clay keeps claude -p while packaged local owner mode uses the SDK", %{project: p} do
      Application.put_env(:clay, :local, true)
      assert {:ok, {_node, [_script], _env, %{input: _}}} = Claude.command(p, "Hi", nil, [])

      Application.put_env(:clay, :hosted, true)
      assert {:ok, {_exe, ["-p" | _], _env}} = Claude.command(p, "Hi", nil, [])
    end
  end

  @tag spec: "clay.agent_runtime.claude_sdk_lines"
  test "Claude's decoder reads the sidecar's lines and leaves a subagent's text and usage out" do
    usage = %{"input_tokens" => 3, "output_tokens" => 9}

    write = %{
      "type" => "tool_use",
      "id" => "t1",
      "name" => "Write",
      "input" => %{"file_path" => "a.scad"}
    }

    text = %{"type" => "text", "text" => "Subagent notes"}

    for {line, expected} <- [
          {%{"type" => "clay_can_use_tool", "id" => "r1", "tool_name" => "Bash"},
           [{:permission, %{"type" => "clay_can_use_tool", "id" => "r1", "tool_name" => "Bash"}}]},
          {%{"type" => "clay_settings", "error" => "boom"}, [{:settings, %{"error" => "boom"}}]},
          {%{"type" => "clay_error", "message" => "SDK threw"}, [{:done, "SDK threw"}]},
          {%{"type" => "system", "subtype" => "background_tasks_changed", "tasks" => [%{}, %{}]},
           [{:background, 2}]},
          {%{
             "type" => "stream_event",
             "parent_tool_use_id" => "task1",
             "event" => %{
               "type" => "content_block_delta",
               "delta" => %{"type" => "text_delta", "text" => "x"}
             }
           }, []},
          {%{
             "type" => "assistant",
             "parent_tool_use_id" => "task1",
             "message" => %{"id" => "m1", "content" => [text, write], "usage" => usage}
           },
           [
             {:tool, "Write", "a.scad"},
             {:call, "Write", %{"file_path" => "a.scad"}},
             {:tool_open, "t1"},
             {:file_call, "t1", "a.scad"}
           ]},
          {%{
             "type" => "assistant",
             "message" => %{"id" => "m2", "content" => [text], "usage" => usage}
           },
           [{:text, "Subagent notes"}, {:usage, {:message, "m2"}, Clay.Agent.Usage.claude(usage)}]},
          {%{
             "type" => "system",
             "subtype" => "init",
             "session_id" => "s1",
             "mcp_servers" => [
               %{"name" => "clay", "status" => "connected"},
               %{"name" => "claude.ai Gmail", "status" => "connected"}
             ]
           }, [{:session, "s1"}, {:runtime, %{model: nil, payer: nil, capabilities: []}}]}
        ] do
      assert Claude.decode(line) == expected, inspect(line)
    end
  end

  @tag spec: "clay.agent_runtime.turn_ends_after_reply"
  test "Claude's decoder reads the end of the turn's reply from the stream, not a subagent's" do
    ended = %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}}
    calls = %{"type" => "message_delta", "delta" => %{"stop_reason" => "tool_use"}}
    stream = &%{"type" => "stream_event", "parent_tool_use_id" => &1, "event" => &2}

    assert Claude.decode(stream.(nil, ended)) == [:replied]
    assert Claude.decode(stream.(nil, calls)) == []
    assert Claude.decode(stream.("task1", ended)) == []
  end

  @tag spec: "clay.drafting_rule.sandbox_leaves_the_rest"
  test "Claude and Codex command environments run the shared OpenSCAD stub outside Mac owner mode",
       %{project: p} do
    # Mac owner mode does not prepend the OpenSCAD stub.
    assert {:ok, {_exe, _args, mac_env}} = Claude.command(p, "Make a lid", nil, [])
    {"PATH", mac_path} = List.keyfind(mac_env, "PATH", 0)
    refute String.starts_with?(mac_path, Application.app_dir(:clay, "priv/agent/bin"))

    # Packaged local mode (non-Mac container) prepends the shared OpenSCAD stub.
    Application.put_env(:clay, :local, true)

    for session <- [nil, "old-session"] do
      assert {:ok, {_exe, _args, claude_env}} = Claude.command(p, "Make a lid", session, [])
      {_exe, _args, codex_env} = Codex.build(p, "Make a lid", session, [], [])
      assert List.keyfind(claude_env, "PATH", 0) == List.keyfind(codex_env, "PATH", 0)

      for env <- [claude_env, codex_env] do
        {output, code} =
          System.cmd("/bin/sh", ["-c", "openscad --version"],
            env: Enum.filter(env, fn {key, _} -> key == "PATH" end),
            stderr_to_stdout: true
          )

        assert code == 1
        assert output =~ "Use Clay's MCP tools"
        refute output =~ "Incompatible processor"
      end
    end
  end

  @tag spec: "clay.drafting_rule.local_only"
  test "packaged Clay Local skips CLI sandboxes and allows direct Main tool calls in owner mode",
       %{project: p} do
    Application.put_env(:clay, :local, true)

    for session <- [nil, "old-session"] do
      assert {:ok, {_exe, claude, _env}} = Claude.command(p, "Make a lid", session, [])

      {_exe, codex, _env} =
        Codex.build(p, "Make a lid", session, [], chatgpt_access_token: "fake-access-token")

      refute "--disallowedTools" in claude
      refute "--settings" in claude
      refute Enum.any?(codex, &String.contains?(&1, ["default_permissions", "permissions.clay"]))
      assert ~s(sandbox_mode="danger-full-access") in codex
    end

    actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: Project.key(p)}
    assert {:ok, ^p, %{}, nil} = Clay.MCP.DraftCalls.target("set_params", %{}, p, actor)
  end

  @tag spec: "clay.drafting_rule.cli_refuses_main_writes"
  test "Codex runs unrestricted on Main in owner mode and isolates proposal forks on fresh and exec resume",
       %{
         project: p
       } do
    proposal = %{p | parent_id: Ecto.UUID.generate()}

    for session <- [nil, "old-session"] do
      {_exe, main_args, _env} = Codex.build(p, "Make a lid", session, [], [])
      assert ~s(sandbox_mode="danger-full-access") in main_args
      refute ~s(default_permissions="clay") in main_args

      {_exe, args, _env} = Codex.build(proposal, "Make a lid", session, [], [])
      assert ~s(sandbox_mode="workspace-write") in args
      assert ~s(default_permissions="clay") in args
      config = Enum.find(args, &String.starts_with?(&1, "permissions.clay.filesystem="))
      assert "permissions.clay.network={enabled=true}" in args
      assert config =~ ~s(":root"="read")
      assert config =~ ~s(":tmpdir"="write")
      assert config =~ ~s(":workspace_roots"={"."="write"})
      if session, do: assert(Enum.take(args, 3) == ["exec", "resume", session])
    end
  end

  @tag spec: "clay.drafting_rule.local_only"
  test "hosted commands carry no draft restrictions or main snapshot", %{project: p} do
    Application.put_env(:clay, :hosted, true)

    for session <- [nil, "old-session"] do
      assert {:ok, {_exe, claude, _env}} = Claude.command(p, "Make a lid", session, [])
      {_exe, codex, _env} = Codex.build(p, "Make a lid", session, [], [])
      refute "--disallowedTools" in claude
      refute "--settings" in claude
      refute Enum.any?(codex, &String.contains?(&1, "permissions.clay"))
    end

    Drafts.save_main(p)
    refute File.exists?(Project.path(p, "drafts/main.json"))
  end

  @tag spec: "clay.agent_runtime.tools_required"
  test "only the local Codex 0.166.0 requires Clay's MCP server", %{project: p} do
    required = "mcp_servers.clay.required=true"

    for {local, hosted, expected} <- [
          {false, false, true},
          {true, false, false},
          {false, true, false}
        ],
        session <- [nil, "old-session"] do
      Application.put_env(:clay, :local, local)
      Application.put_env(:clay, :hosted, hosted)
      {_exe, args, _env} = Codex.build(p, "Make a lid", session, [], [])
      assert required in args == expected
    end
  end

  @tag spec: "clay.agent_runtime.isolation"
  test "every Claude launch reads the person's settings files and keeps Clay's own --settings", %{
    project: p
  } do
    proposal = %{p | parent_id: Ecto.UUID.generate()}

    for {local, hosted, project, clay_settings?} <- [
          {false, false, p, false},
          {false, false, proposal, true},
          {true, false, p, false},
          {true, false, proposal, false},
          {false, true, p, false}
        ],
        session <- [nil, "old-session"] do
      Application.put_env(:clay, :local, local)
      Application.put_env(:clay, :hosted, hosted)
      assert {:ok, {_exe, args, _env}} = Claude.command(project, "Make a lid", session, [])
      refute "--setting-sources" in args
      refute "--strict-mcp-config" in args
      assert "--settings" in args == clay_settings?
    end
  end

  @tag spec: "clay.agent_runtime.resolved_model"
  test "a turn starts with the payer Clay already knows", %{project: p} do
    for {local, hosted, backend, payer} <- [
          {false, false, "claude", nil},
          {false, false, "codex", nil},
          {true, false, "codex", :plan},
          {false, true, "codex", :clay}
        ] do
      Application.put_env(:clay, :local, local)
      Application.put_env(:clay, :hosted, hosted)
      assert Clay.Agent.Usage.new(%{p | agent_backend: backend}, nil, []).payer == payer
    end
  end

  defp after_flag(args, flag), do: args |> Enum.drop_while(&(&1 != flag)) |> Enum.at(1)
end
