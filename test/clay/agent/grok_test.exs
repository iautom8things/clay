defmodule Clay.Agent.GrokTest do
  # shared: application config grok, grok_catalog_probe, hosted, local and workspace are global
  use Clay.DataCase, async: false
  @moduletag area: :agent
  @moduletag :integration
  @moduletag spec: "clay.model_choice.catalog"

  alias Clay.{Agent, Chat, History, Projects}
  alias Clay.Agent.{Backend, Catalog, Grok, Policy, Usage}
  alias Clay.Agent.Grok.Catalog, as: GrokCatalog

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    originals =
      for key <- [:grok, :grok_catalog_probe, :hosted, :local, :workspace],
          do: {key, Application.fetch_env(:clay, key)}

    env =
      for key <- ~w(CLAY_FAKE_GROK_LOG CLAY_FAKE_GROK_MODE),
          do: {key, System.get_env(key)}

    fake = write_fake_grok!(tmp)
    log = Path.join(tmp, "grok-requests.jsonl")
    workspace = Path.join(tmp, "workspace")
    File.mkdir_p!(workspace)

    Application.put_env(:clay, :grok, fake)
    Application.put_env(:clay, :hosted, false)
    Application.put_env(:clay, :local, false)
    Application.put_env(:clay, :workspace, workspace)
    System.put_env("CLAY_FAKE_GROK_LOG", log)
    System.delete_env("CLAY_FAKE_GROK_MODE")

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(originals)

      for {key, value} <- env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      History.settle()
    end)

    %{root: tmp, fake: fake, log: log}
  end

  test "Grok catalog discovers models and per-model reasoning efforts from ACP initialize", %{
    fake: fake
  } do
    assert Grok.available?()
    assert "grok" in Backend.names()
    assert Backend.for("grok") == Grok
    assert Clay.Proposals.Readiness.reason("grok") == nil

    Application.put_env(:clay, :grok, false)
    assert Clay.Proposals.Readiness.reason("grok") == "Install and sign in to Grok first"
    Application.put_env(:clay, :grok, fake)

    assert {:ok, models} = GrokCatalog.probe(binary: fake)
    assert Enum.map(models, & &1.id) == ~w(grok-4.7 grok-4.5)

    g47 = Enum.find(models, &(&1.id == "grok-4.7"))
    assert g47.label == "Grok 4.7"
    assert g47.efforts == ~w(low medium high xhigh)
    assert g47.default_effort == "high"
    assert g47.provider_default == true

    g45 = Enum.find(models, &(&1.id == "grok-4.5"))
    assert g45.efforts == ~w(low medium high)
    assert g45.provider_default == false
  end

  test "Grok decode handles streaming deltas, thoughts, use_tool MCP calls, runtime model and usage" do
    assert Grok.decode(%{"type" => "clay.session", "sessionId" => "g-1"}) == [{:session, "g-1"}]
    assert Grok.decode(%{"type" => "clay.message", "text" => "Ready."}) == [{:text, "Ready."}]

    assert Grok.decode(%{
             "type" => "clay.config",
             "configOptions" => [
               %{"id" => "model", "currentValue" => "grok-4.7"},
               %{"id" => "reasoning_effort", "currentValue" => "xhigh"}
             ]
           }) == [{:runtime, %{model: "grok-4.7", effort: "xhigh"}}]

    tool_call = %{
      "method" => "session/update",
      "params" => %{
        "update" => %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => "call-1",
          "title" => "use_tool",
          "rawInput" => %{"tool_name" => "clay__scene", "tool_input" => %{"id" => "lid"}},
          "_meta" => %{"x.ai/tool" => %{"name" => "use_tool", "kind" => "other"}}
        }
      }
    }

    assert [
             {:tool, "scene", "lid"},
             {:tool_open, "call-1"},
             {:call, "scene", %{"id" => "lid"}}
           ] = Grok.decode(tool_call)

    tool_done = %{
      "method" => "session/update",
      "params" => %{
        "update" => %{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => "call-1",
          "status" => "completed",
          "rawOutput" => %{"type" => "MCP", "output" => %{"OkayOutput" => "scene ok"}}
        }
      }
    }

    assert [{:tool_closed, "call-1"}, {:result, "scene ok"}] = Grok.decode(tool_done)

    turn_completed = %{
      "method" => "_x.ai/session/update",
      "params" => %{
        "update" => %{
          "sessionUpdate" => "turn_completed",
          "usage" => %{
            "inputTokens" => 1200,
            "outputTokens" => 80,
            "cachedReadTokens" => 400,
            "cacheCreationTokens" => 50,
            "reasoningTokens" => 20,
            "modelUsage" => %{"grok-4.7" => %{}}
          }
        }
      }
    }

    assert [
             {:runtime, %{model: "grok-4.7", models: ["grok-4.7"]}},
             {:usage, :turn, counts}
           ] = Grok.decode(turn_completed)

    assert counts == %{
             "ordinary_input" => 1200,
             "cache_write" => 50,
             "cache_read" => 400,
             "output" => 100
           }

    usage =
      Usage.new()
      |> Usage.put_runtime(%{model: "grok-4.7", effort: "high"})
      |> Usage.put(:turn, counts)
      |> Usage.summary("grok")

    assert usage["runtime"] == %{"model" => "grok-4.7", "effort" => "high"}
    assert Usage.text(usage) =~ "Grok · Grok 4.7 · High."
    assert Usage.text(usage) =~ "1200 input, 50 cache write, 400 cache read, 100 output"
  end

  test "Policy.from_grok_hook allows Clay MCP tools and draft writes while refusing Main writes",
       %{root: root} do
    facts = %{
      cwd: root,
      main_files: ["main.scad"],
      write_roots: [root],
      mcp_tools: ["scene"]
    }

    mcp_call =
      Policy.from_grok_hook(%{
        "toolName" => "use_tool",
        "toolInput" => %{"tool_name" => "clay__scene", "tool_input" => %{}},
        "cwd" => root
      })

    assert {:allow, _} = Policy.decide(facts, mcp_call)

    main_write =
      Policy.from_grok_hook(%{
        "toolName" => "write_file",
        "toolInput" => %{"file_path" => Path.join(root, "main.scad")},
        "cwd" => root
      })

    assert {:deny, reason} = Policy.decide(facts, main_write)
    assert reason =~ "main.scad"

    owner_facts = Map.merge(facts, %{owner_mode: true, proposal?: false})
    assert {:allow, _} = Policy.decide(owner_facts, main_write)
  end

  test "Grok ACP turn runs through Agent with MCP hook check, model/effort config, resume and usage",
       %{log: log} do
    {:ok, project} = Projects.create("Grok Box")

    project =
      Projects.update(project,
        agent_backend: "grok",
        agent_settings: %{"grok" => %{"model" => "grok-4.7", "effort" => "xhigh"}}
      )

    start_supervised!({Agent, project.id})
    Chat.subscribe(project.id)

    for _ <- 1..2 do
      assert :ok = Agent.send_message(project.id, "Check this box")
      assert_receive {:agent, :idle}, 30_000
    end

    updated = Projects.get!(project.id)
    assert updated.agent_sessions["grok"] == "grok-session-1"

    history = Chat.history(updated)

    assert Enum.count(
             history,
             &(&1["kind"] == "assistant" and &1["text"] == "Grok built the draft.")
           ) == 2

    assert Enum.any?(history, &(&1["kind"] == "tool" and &1["name"] == "scene"))
    refute Enum.any?(history, &(&1["kind"] == "denied"))

    [last_usage | _] = Enum.reverse(updated.agent_usage)
    assert last_usage["backend"] == "grok"

    assert last_usage["requested"] == %{
             "backend" => "grok",
             "model" => "grok-4.7",
             "effort" => "xhigh",
             "default" => false
           }

    assert last_usage["passed"] == %{"model" => "grok-4.7", "effort" => "xhigh"}
    assert last_usage["runtime"] == %{"model" => "grok-4.7", "effort" => "xhigh"}

    requests =
      log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    assert Enum.any?(requests, &(&1["method"] == "session/new"))
    assert Enum.any?(requests, &(&1["method"] == "session/resume"))

    assert Enum.any?(
             requests,
             &(&1["method"] == "session/set_config_option" and
                 get_in(&1, ["params", "configId"]) == "reasoning_effort" and
                 get_in(&1, ["params", "value"]) == "xhigh")
           )

    assert Catalog.models("grok") != []
  end

  defp write_fake_grok!(dir) do
    path = Path.join(dir, "fake_grok")

    File.write!(path, """
    #!/usr/bin/env python3
    import json, os, sys
    from pathlib import Path

    log = os.environ.get("CLAY_FAKE_GROK_LOG")
    pending_prompt = None

    def emit(msg):
        print(json.dumps(msg), flush=True)

    def record(msg):
        if log:
            with open(log, "a") as f:
                f.write(json.dumps(msg) + "\\n")

    def reply(req, result):
        emit({"jsonrpc": "2.0", "id": req["id"], "result": result})

    for line in sys.stdin:
        req = json.loads(line)
        record(req)
        method = req.get("method")
        params = req.get("params", {})

        if method == "initialize":
            reply(req, {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": True,
                    "mcpCapabilities": {"http": True},
                    "sessionCapabilities": {"resume": {}, "close": {}}
                },
                "_meta": {
                    "modelState": {
                        "currentModelId": "grok-4.7",
                        "availableModels": [
                            {
                                "modelId": "grok-4.7",
                                "name": "Grok 4.7",
                                "_meta": {
                                    "supportsReasoningEffort": True,
                                    "reasoningEffort": "high",
                                    "reasoningEfforts": [
                                        {"value": "xhigh", "default": False},
                                        {"value": "high", "default": True},
                                        {"value": "medium", "default": False},
                                        {"value": "low", "default": False}
                                    ]
                                }
                            },
                            {
                                "modelId": "grok-4.5",
                                "name": "Grok 4.5",
                                "_meta": {
                                    "supportsReasoningEffort": True,
                                    "reasoningEffort": "high",
                                    "reasoningEfforts": [
                                        {"value": "high", "default": True},
                                        {"value": "medium", "default": False},
                                        {"value": "low", "default": False}
                                    ]
                                }
                            }
                        ]
                    }
                }
            })
        elif method in ("session/new", "session/resume", "session/load"):
            reply(req, {
                "sessionId": "grok-session-1",
                "configOptions": [
                    {"id": "model", "category": "model", "currentValue": "grok-4.7", "options": [{"value": "grok-4.7", "name": "Grok 4.7"}]},
                    {"id": "reasoning_effort", "category": "reasoning_effort", "currentValue": "high", "options": [{"value": "high", "name": "High"}, {"value": "xhigh", "name": "Extra High"}]}
                ]
            })
        elif method == "session/set_config_option":
            cid = params.get("configId")
            val = params.get("value")
            opts = [
                {"id": "model", "category": "model", "currentValue": val if cid == "model" else "grok-4.7"},
                {"id": "reasoning_effort", "category": "reasoning_effort", "currentValue": val if cid == "reasoning_effort" else "high"}
            ]
            reply(req, {"configOptions": opts})
        elif method == "session/prompt":
            pending_prompt = req
            # Exercise _x.ai/hooks/run pre_tool_use against Main (must be denied).
            emit({
                "jsonrpc": "2.0",
                "id": "hook-1",
                "method": "_x.ai/hooks/run",
                "params": {
                    "hookCallbackId": "clay-pre",
                    "hookEventName": "pre_tool_use",
                    "cwd": os.getcwd(),
                    "toolName": "write_file",
                    "toolInput": {"file_path": str(Path(os.getcwd()) / "main.scad")},
                    "toolInputTruncated": False
                }
            })
        elif req.get("id") == "hook-1":
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "grok-session-1",
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "call-scene-1",
                        "title": "use_tool",
                        "rawInput": {"tool_name": "clay__scene", "tool_input": {}},
                        "_meta": {"x.ai/tool": {"name": "use_tool", "kind": "other"}}
                    }
                }
            })
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "grok-session-1",
                    "update": {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": "call-scene-1",
                        "status": "completed",
                        "rawOutput": {"type": "MCP", "output": {"OkayOutput": "ok"}}
                    }
                }
            })
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "grok-session-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "Grok built the draft."}
                    }
                }
            })
            reply(pending_prompt, {
                "stopReason": "end_turn",
                "_meta": {
                    "usage": {
                        "inputTokens": 500,
                        "outputTokens": 40,
                        "cachedReadTokens": 100,
                        "cacheCreationTokens": 0,
                        "reasoningTokens": 10
                    }
                }
            })
    """)

    File.chmod!(path, 0o755)
    path
  end
end
