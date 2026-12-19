defmodule Clay.Agent.CodexWorkerTest do
  # shared: application config codex_config is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.Agent.Codex
  alias Clay.Agent.Codex.Hosted
  alias Clay.Gates.FakeOpenAI
  alias Clay.Project

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    for {key, value} <- [hosted: true, role: :worker, codex_config: %{}] do
      previous = Application.fetch_env(:clay, key)
      Application.put_env(:clay, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:clay, key, old)
          :error -> Application.delete_env(:clay, key)
        end
      end)
    end

    %{project: %Project{slug: "worker", dir: directory}}
  end

  test "worker settings win on fresh and resumed turns and keep capability out of arguments", %{
    project: project
  } do
    Application.put_env(:clay, :codex_config, %{
      "model_provider" => "openai",
      "sandbox_mode" => "workspace-write",
      "web_search" => "live",
      "model_auto_compact_token_limit" => 999_999,
      "features.multi_agent" => true,
      "model_providers.clay_gateway.experimental_bearer_token" => "inherited-token"
    })

    for session <- [nil, "saved-thread"] do
      {_exe, args, env} =
        Codex.build(project, "Make a box", session, ["reference.png"],
          gateway_url: "https://gateway.clay.internal:444/v1",
          capability: "session-capability-canary"
        )

      settings = config(args)
      assert settings["model_provider"] == ~s("clay_gateway")
      assert settings["sandbox_mode"] == ~s("danger-full-access")
      assert settings["web_search"] == ~s("disabled")
      assert settings["model_auto_compact_token_limit"] == "200000"
      assert settings["approval_policy"] == ~s("never")
      assert settings["features.multi_agent"] == "false"
      assert settings["features.multi_agent_v2"] == "false"
      assert settings["agents.enabled"] == "false"
      assert settings["model_providers.clay_gateway"] =~ ~s(env_key="CLAY_SESSION_CAPABILITY")
      assert settings["model_providers.clay_gateway"] =~ "supports_websockets=false"
      refute settings["model_providers.clay_gateway"] =~ "experimental_bearer_token"
      assert "--ignore-user-config" in args
      assert "--ignore-rules" in args
      refute Enum.any?(args, &String.contains?(&1, "session-capability-canary"))
      assert {"CLAY_SESSION_CAPABILITY", "session-capability-canary"} in env
      assert {"CLAY_MCP_TOKEN", "session-capability-canary"} in env
      assert {"OPENAI_API_KEY", false} in env
      assert {"CODEX_API_KEY", false} in env
      assert {"CODEX_HOME", Hosted.home(project)} in env
      assert File.dir?(Hosted.home(project))
      assert ("--image=" <> Path.join(project.dir, "reference.png")) in args
    end
  end

  test "a worker cannot fall back to a provider without bootstrap credentials", %{
    project: project
  } do
    assert_raise ArgumentError, "Worker bootstrap credentials are required", fn ->
      Codex.command(project, "Make a box", nil, [])
    end

    for capability <- [nil, "", String.duplicate("x", 8193)] do
      assert_raise ArgumentError, "A session capability is required", fn ->
        Codex.build(project, "Make a box", nil, [],
          gateway_url: "https://gateway.clay.internal/v1",
          capability: capability
        )
      end
    end

    refute File.exists?(Hosted.home(project))
  end

  test "the backend callback reads the worker owner's credentials and a restart clears them", %{
    project: project
  } do
    owner = start_supervised!(Clay.Runner.Worker)

    assert_raise ArgumentError, "Worker bootstrap credentials are required", fn ->
      Codex.command(project, "Make a box", nil, [])
    end

    credentials = %{
      "capability" => "bootstrap-capability-canary",
      "session_id" => Ecto.UUID.generate()
    }

    assert :ok =
             Clay.Runner.Worker.authenticate(credentials, "https://gateway.clay.internal:444/v1")

    assert {:error, :worker_already_authenticated} =
             Clay.Runner.Worker.authenticate(credentials, "https://other.invalid/v1")

    parent = self()

    start_supervised!(
      {Task,
       fn ->
         send(parent, {:command, Codex.command(project, "Make a box", nil, [])})
       end}
    )

    assert_receive {:command, {:ok, {_exe, args, env}}}
    assert {"CLAY_SESSION_CAPABILITY", credentials["capability"]} in env
    assert config(args)["model_providers.clay_gateway"] =~ "gateway.clay.internal:444/v1"
    refute inspect(:sys.get_status(owner)) =~ credentials["capability"]
    stop_supervised!(Clay.Runner.Worker)
    start_supervised!(Clay.Runner.Worker)

    assert_raise ArgumentError, "Worker bootstrap credentials are required", fn ->
      Codex.command(project, "Make a box", nil, [])
    end
  end

  test "the worker's Codex runs Clay's tools in code mode, with the worker's prompt and reminder",
       %{project: project} do
    opts = [gateway_url: "https://gateway.clay.internal:444/v1", capability: "fixture"]
    {_exe, args, _env} = Codex.build(project, "Make a box", nil, [], opts)
    settings = config(args)

    assert settings["features.code_mode_host"] == "true"
    assert settings["features.code_mode"] == "false"
    refute Map.has_key?(settings, "mcp_servers.clay.enabled")
    assert settings["mcp_servers.clay.url"] =~ ~r{^"http://127\.0\.0\.1:\d+/mcp/}

    instructions = Jason.decode!(settings["developer_instructions"])

    assert String.starts_with?(
             instructions,
             Clay.Agent.Prompt.system(%{project | dir: "."}, :worker)
           )

    assert String.ends_with?(
             instructions,
             "\nClay's tools run inside `exec` as `await tools.mcp__clay__<name>({...})`; pass a picture to `image()` to see it."
           )

    refute instructions =~ "variants"
    assert List.last(args) == "Make a box\n\n" <> Clay.Agent.Prompt.reminder(project, :worker)
  end

  test "provider URL must be an HTTPS gateway or a local fixture", %{project: project} do
    for url <- [
          "https://gateway.clay.internal",
          "http://external.invalid/v1",
          "https://secret@gateway.clay.internal/v1",
          "https://gateway.clay.internal/v1?key=secret",
          "https://gateway.clay.internal/v1#fragment",
          nil
        ] do
      message =
        if is_nil(url),
          do: "A gateway URL is required",
          else: "Gateway URL must use HTTPS and end in /v1; local HTTP is allowed"

      assert_raise ArgumentError, message, fn ->
        Hosted.prepare(project, gateway_url: url, capability: "fixture")
      end
    end
  end

  # Codex 0.160's messages, measured against fakes that answer as the gateway
  # does, the 413 over TLS and HTTP/2.
  test "a thread is too large on the gateway's size refusals only, and full when Codex says so" do
    full =
      "Codex ran out of room in the model's context window. Start a new thread or clear earlier history before retrying."

    too_large = [
      ~s({"error":"context_limit"}),
      ~s(unexpected status 413 Payload Too Large: {"error":"body_too_large"}, url: https://gateway.clay.internal:444/v1/responses)
    ]

    others = [
      "stream disconnected before completion: error sending request",
      "Connection failed: error sending request",
      "stream disconnected",
      ~s({"error":"input_forbidden"}),
      full
    ]

    for error <- too_large, do: assert(Hosted.thread_too_large?(error))
    for error <- others, do: refute(Hosted.thread_too_large?(error))
    assert Hosted.context_full?(full)
    for error <- too_large ++ List.delete(others, full), do: refute(Hosted.context_full?(error))
  end

  test "a full thread compacts until its rollouts reach 24 MiB", %{project: project} do
    [thread, other] = for _ <- 1..2, do: Ecto.UUID.generate()
    assert Hosted.compactable?(project, thread)

    # Codex 0.160 keeps a thread in a rollout for each day it ran.
    rollout(project, "09", thread, 12 * 1_048_576)
    rollout(project, "10", thread, 12 * 1_048_576 - 1)
    rollout(project, "10", other, 1)
    assert Hosted.compactable?(project, thread)

    rollout(project, "10", thread, 12 * 1_048_576)
    refute Hosted.compactable?(project, thread)
    assert Hosted.compactable?(project, other)
  end

  # A sparse rollout of `bytes`, which takes no room on disk.
  defp rollout(project, day, thread, bytes) do
    path =
      Path.join(
        Hosted.home(project),
        "sessions/2026/10/#{day}/rollout-2026-10-#{day}T12-01-40-#{thread}.jsonl"
      )

    File.mkdir_p!(Path.dirname(path))
    {:ok, file} = :file.open(path, [:write, :raw])
    {:ok, _} = :file.position(file, bytes)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
  end

  # The tables Codex 0.160 names a thread in, as its databases set them up.
  @codex_dbs """
  import sqlite3, sys
  home, refused, kept = sys.argv[1:]
  history = sqlite3.connect(home + "/thread_history_1.sqlite")
  history.execute("pragma auto_vacuum = incremental")
  history.execute("pragma journal_mode = wal")
  history.execute("create table thread_items (thread_id text, turn_id text, item_id text, item_json text)")
  history.execute("create table thread_turns (thread_id text, turn_id text)")
  for thread, size in ((refused, 2_000_000), (kept, 1_000)):
      for n in range(4):
          history.execute("insert into thread_items values (?, 't', ?, ?)", (thread, str(n), "x" * size))
      history.execute("insert into thread_turns values (?, 't')", (thread,))
  history.commit()
  state = sqlite3.connect(home + "/state_5.sqlite")
  state.execute("create table threads (id text primary key, rollout_path text)")
  state.executemany("insert into threads values (?, '')", ((refused,), (kept,)))
  state.commit()
  """

  @tag :capture_log
  test "a forgotten thread loses its rollouts and its rows, and its databases shrink",
       %{project: project, tmp_dir: tmp} do
    [refused, kept] = for _ <- 1..2, do: Ecto.UUID.generate()
    home = Hosted.home!(project)
    sessions = Path.join(home, "sessions/2026/10/10")
    File.mkdir_p!(sessions)

    for thread <- [refused, kept],
        do: File.write!(Path.join(sessions, "rollout-2026-10-10T12-01-40-#{thread}.jsonl"), "{}")

    {"", 0} = System.cmd("python3", ["-I", "-c", @codex_dbs, home, refused, kept])
    history = Path.join(home, "thread_history_1.sqlite")
    before = File.stat!(history).size

    # The agent can leave anything at a database's name.
    File.write!(Path.join(home, "planted.sqlite"), "not a database")
    outside = Path.join(tmp, "outside.sqlite")
    File.cp!(Path.join(home, "state_5.sqlite"), outside)
    File.ln_s!(outside, Path.join(home, "linked.sqlite"))

    assert Hosted.forget_thread(project, refused) == :ok

    assert [kept_rollout] = Path.wildcard(Path.join(sessions, "*"))
    assert kept_rollout =~ kept
    assert File.stat!(history).size < div(before, 10)

    assert rows(history, "select thread_id, count(*) from thread_items group by 1") == [[kept, 4]]
    assert rows(history, "select thread_id from thread_turns") == [[kept]]
    assert rows(Path.join(home, "state_5.sqlite"), "select id from threads") == [[kept]]
    assert rows(outside, "select count(*) from threads") == [[2]]
    assert File.read!(Path.join(home, "planted.sqlite")) == "not a database"
  end

  defp rows(database, sql) do
    script =
      "import json, sqlite3, sys; print(json.dumps(sqlite3.connect(sys.argv[1]).execute(sys.argv[2]).fetchall()))"

    {json, 0} = System.cmd("python3", ["-I", "-c", script, database, sql])
    Jason.decode!(json)
  end

  @tag :codex
  @tag :isolated_codex
  @tag timeout: to_timeout(minute: 2)
  test "real CLI uses capability HTTP, disables tools and resumes checkpointed state", %{
    project: project,
    tmp_dir: directory
  } do
    provider = start_supervised!({FakeOpenAI, owner: self(), mode: :scripted})
    url = "http://127.0.0.1:#{FakeOpenAI.port(provider)}/v1"
    Application.put_env(:clay, :codex_config, %{"mcp_servers.clay.enabled" => false})
    opts = [gateway_url: url, capability: "fixture-capability-canary"]
    seed = run_turn(project, nil, opts)

    session =
      Enum.find_value(seed, fn
        {:session, id} -> id
        _ -> nil
      end)

    assert is_binary(session)
    assert {:text, "Box complete."} in seed
    assert {:done, nil} in seed
    assert Path.wildcard(Path.join(Hosted.home(project), "sessions/**/*.jsonl")) != []

    archive = Path.join(Path.dirname(directory), "#{Path.basename(directory)}.tar.zst")
    on_exit(fn -> File.rm(archive) end)
    assert {:ok, _} = Clay.Storage.Archive.pack(directory, archive)
    File.rm_rf!(directory)
    assert :ok = Clay.Storage.Archive.unpack(archive, directory)
    resumed = run_turn(project, session, opts)
    assert {:session, session} in resumed
    assert {:text, "Box complete."} in resumed
    assert {:done, nil} in resumed

    for path <- Path.wildcard(Path.join(Hosted.home(project), "**/*")), File.regular?(path) do
      refute File.read!(path) =~ "fixture-capability-canary"
    end
  end

  defp run_turn(project, session, opts) do
    {exe, args, env} = Codex.build(project, "Make a box", session, [], opts)
    parent = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           result =
             Clay.Process.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" < /dev/null), exe | args],
               env: env,
               cd: project.dir,
               timeout: to_timeout(second: 30),
               stderr: Path.join(project.dir, "cli-stderr")
             )

           send(parent, {:cli_result, self(), result})
         end},
        id: make_ref()
      )

    {request, id, body, headers} =
      receive do
        {:openai_request, request, id, "/v1/responses", body, headers} ->
          {request, id, body, headers}

        {:cli_result, ^pid, result} ->
          flunk(
            "CLI exited before requesting the fake: #{inspect(result)} #{File.read!(Path.join(project.dir, "cli-stderr"))}"
          )
      after
        to_timeout(second: 35) -> flunk("CLI sent no request to the fake")
      end

    assert {"authorization", "Bearer fixture-capability-canary"} in headers
    assert body["model"] == "gpt-6.1-sol"
    assert body["stream"] == true

    refute Enum.any?(
             tool_names(body),
             &(&1 in ~w(web_search spawn_agent send_message wait_agent))
           )

    send(request, {:openai_response, id, [message()]})
    assert_receive {:cli_result, ^pid, {output, 0}}, to_timeout(second: 20)

    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, event} -> Codex.decode(event)
        _ -> []
      end
    end)
  end

  defp message do
    %{
      "id" => "message_box",
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => "Box complete.", "annotations" => []}]
    }
  end

  defp tool_names(body) do
    tools = body["tools"] || Enum.flat_map(body["input"], &Map.get(&1, "tools", []))
    Enum.flat_map(tools, &names/1)
  end

  defp names(tool),
    do: [tool["name"] || tool["type"]] ++ Enum.flat_map(tool["tools"] || [], &names/1)

  defp config(args) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [key, _] -> key == "-c" end)
    |> Map.new(fn [_, setting] ->
      [key, value] = String.split(setting, "=", parts: 2)
      {key, value}
    end)
  end
end
