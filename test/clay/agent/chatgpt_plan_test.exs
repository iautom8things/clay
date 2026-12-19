defmodule Clay.Agent.ChatGPTPlanTest do
  # Clay Local turns: Codex pays with the owner's ChatGPT plan, or doesn't start.
  # shared: application config agent_backends, chatgpt, codex, local and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent

  alias Clay.{Agent, Chat, History, Projects}
  alias Clay.Agent.Codex
  alias Clay.ChatGPT.{OAuth, PlanUnavailable}
  alias Clay.Projects.Record

  @keys [:workspace, :codex, :screen_chat, :local, :chatgpt, :agent_backends]

  setup do
    original = Map.new(@keys, &{&1, Application.fetch_env(:clay, &1)})
    tmp = Path.join(System.tmp_dir!(), "clay-chatgpt-plan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    token_file = Path.join(tmp, "local/chatgpt.json")

    Application.put_env(:clay, :workspace, Path.join(tmp, "projects"))
    Application.put_env(:clay, :screen_chat, false)
    Application.put_env(:clay, :local, true)
    Application.put_env(:clay, :agent_backends, ["codex"])

    Application.put_env(
      :clay,
      :chatgpt,
      Keyword.put(Application.get_env(:clay, :chatgpt, []), :file, token_file)
    )

    # The stubs are read by the ChatGPT process, not the test.
    Req.Test.set_req_test_to_shared()

    # A stand-in for `codex exec` that records what it was given.
    seen = Path.join(tmp, "codex-seen")
    cli = Path.join(tmp, "fake-codex")

    File.write!(cli, """
    #!/bin/sh
    printf '%s\\n' "$@" > #{seen}.args
    env > #{seen}.env
    echo '{"type":"thread.started","thread_id":"thread-1"}'
    echo '{"type":"item.completed","item":{"type":"agent_message","text":"Box made"}}'
    echo '{"type":"turn.completed","usage":{}}'
    """)

    File.chmod!(cli, 0o755)
    Application.put_env(:clay, :codex, cli)

    on_exit(fn ->
      Req.Test.set_req_test_to_private()

      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      History.settle()
      File.rm_rf!(tmp)
    end)

    {:ok, project} = Projects.create("Plan box")
    %{project: project, seen: seen, cli: cli, token_file: token_file}
  end

  test "a signed-in turn runs Codex on the plan provider, with the token but no server secrets in its env",
       %{project: project, seen: seen, token_file: token_file} do
    sign_in(token_file)

    withheld =
      ~w(OPENAI_API_KEY CODEX_API_KEY SECRET_KEY_BASE RELEASE_COOKIE DATABASE_URL
         CLAY_SESSION_SIGNING_KEY)

    previous = Map.new(withheld, &{&1, System.get_env(&1)})
    for name <- withheld, do: System.put_env(name, "server-secret")

    on_exit(fn ->
      for {name, value} <- previous,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    assert project.agent_backend == "codex"
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))

    Agent.send_message(project.id, "make a box")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Box made"}}, 10_000
    assert_receive {:agent, :idle}, 10_000

    args = File.read!(seen <> ".args")
    env = File.read!(seen <> ".env")
    assert args =~ ~s(model_provider="openai_chatgpt_plan")
    assert args =~ ~s(base_url="https://api.openai.com/v1")
    assert args =~ ~s(env_key="CLAY_CHATGPT_ACCESS_TOKEN")
    refute args =~ "web_search"
    # The agent can write CODEX_HOME: no config.toml or exec rules it leaves there apply.
    assert args =~ "--ignore-user-config\n--ignore-rules\n"
    refute args =~ "plan-access-token"
    assert env =~ "CLAY_CHATGPT_ACCESS_TOKEN=plan-access-token\n"
    assert env =~ "CODEX_HOME=#{Path.join(project.dir, ".clay/codex")}\n"
    refute env =~ "server-secret"

    # The agent's MCP token opens this project only, never the server's own.
    [mcp_token] = Regex.run(~r/^CLAY_MCP_TOKEN=(.*)$/m, env, capture: :all_but_first)
    refute mcp_token == Clay.MCP.Auth.token!()
    project_id = project.id
    assert {:ok, %{project_id: ^project_id}} = Clay.MCP.Auth.verify_project(mcp_token)
  end

  test "a .env Clay can't remove from CODEX_HOME stops the turn before Codex starts", %{
    project: project,
    seen: seen,
    token_file: token_file
  } do
    sign_in(token_file)
    home = Clay.Agent.Codex.Hosted.home(project)
    File.mkdir_p!(home)
    File.write!(Path.join(home, ".env"), "CLAY_CHATGPT_ACCESS_TOKEN=planted\n")
    File.chmod!(home, 0o500)
    on_exit(fn -> File.chmod(home, 0o700) end)

    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    Agent.send_message(project.id, "make a box")

    assert_receive {:chat, %{"kind" => "status", "level" => "error", "text" => text}}, 10_000
    assert text =~ ".clay/codex/.env"
    assert_receive {:agent, :idle}, 10_000
    refute File.exists?(seen <> ".args")
  end

  test "without a ChatGPT sign-in the turn stops before Codex starts", %{
    project: project,
    seen: seen
  } do
    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))

    Agent.send_message(project.id, "make a box")
    assert_receive {:chat, %{"kind" => "status", "level" => "error", "text" => text}}, 10_000
    assert text == "Sign in with ChatGPT on the Usage page to start a turn."
    assert_receive {:agent, :idle}, 10_000
    refute File.exists?(seen <> ".args")
  end

  test "without a sign-in Codex says why, and an eval turn records it rather than crashing", %{
    project: project,
    seen: seen
  } do
    assert {:error, %PlanUnavailable{reason: :signed_out} = error} =
             Codex.command(project, "make a box", nil, [])

    message = Exception.message(error)
    assert message == "Sign in with ChatGPT on the Usage page to start a turn."

    deadline = System.monotonic_time(:millisecond) + to_timeout(second: 10)

    assert %{error: ^message, replies: [], calls: [], timed_out: false} =
             Clay.Eval.Turn.run(project, "make a box", [], nil, deadline)

    refute File.exists?(seen <> ".args")
  end

  test "plan-usage failures read as plain words, and only in Clay Local" do
    limit = %{"type" => "turn.failed", "error" => %{"message" => limit_message()}}
    assert [{:done, text}] = Codex.decode(limit)
    assert text =~ "usage limit is reached"

    busy = ~s(unexpected status 503: {"error":{"code":"subscription_sharing_usage_unavailable"}})
    assert [{:done, text}] = Codex.decode(failed(busy))
    assert text =~ "can't serve your plan's usage right now"

    # A refused token is reported to Clay.Agent; decoding has no side effects.
    revoked = ~s(unexpected status 401 Unauthorized: {"detail":"token revoked"})
    assert [:plan_refused, {:done, text}] = Codex.decode(failed(revoked))
    assert text =~ "ChatGPT refused Clay's session"

    # A 401 from anything but the Responses call is shown as it is.
    tool_auth = "MCP server clay: 401 Unauthorized"
    assert [{:done, ^tool_auth}] = Codex.decode(failed(tool_auth))

    Application.put_env(:clay, :local, false)
    assert [{:done, limit_message()}] == Codex.decode(limit)
    assert [{:done, revoked}] == Codex.decode(failed(revoked))
  end

  test "a turn whose plan token the API refused renews the session for the next turn", %{
    project: project,
    cli: cli,
    token_file: file
  } do
    sign_in(file)
    test = self()

    File.write!(cli, """
    #!/bin/sh
    echo '{"type":"thread.started","thread_id":"thread-1"}'
    echo '{"type":"turn.failed","error":{"message":"unexpected status 401 Unauthorized: {}"}}'
    """)

    Req.Test.stub(OAuth, fn %{request_path: "/api/accounts/oauth/token"} = conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:refresh, URI.decode_query(body)})

      Req.Test.json(conn, %{
        "access_token" => "renewed-token",
        "refresh_token" => "refresh-2",
        "expires_in" => 3600
      })
    end)

    start_supervised!({Agent, project.slug})
    Chat.subscribe(Clay.Project.key(project))
    Agent.send_message(project.id, "make a box")

    assert_receive {:chat, %{"kind" => "status", "text" => "Agent error: ChatGPT refused" <> _}},
                   10_000

    assert_receive {:agent, :idle}, 10_000
    _ = :sys.get_state(Clay.ChatGPT)
    assert_received {:refresh, %{"refresh_token" => "refresh"}}
    assert %{"access_token" => "renewed-token"} = Jason.decode!(File.read!(file))
  end

  defp failed(message), do: %{"type" => "turn.failed", "error" => %{"message" => message}}

  test "only Codex is offered, and a stored Claude choice reads as Codex", %{project: project} do
    assert Repo.get!(Record, project.id).agent_backend == "codex"

    assert_raise ArgumentError, ~s(unknown agent backend "claude"), fn ->
      Projects.update(project, agent_backend: "claude")
    end

    Repo.update_all(from(r in Record, where: r.id == ^project.id), set: [agent_backend: "claude"])
    assert Projects.get!(project.id).agent_backend == "codex"
  end

  defp limit_message,
    do: ~s(unexpected status 429: {"error":{"code":"subscription_sharing_usage_limit_exceeded"}})

  defp sign_in(file) do
    File.mkdir_p!(Path.dirname(file))
    now = System.os_time(:second)

    File.write!(
      file,
      Jason.encode!(%{
        "client_id" => "app_1",
        "access_token" => "plan-access-token",
        "refresh_token" => "refresh",
        "expires_at" => now + 3600,
        "earliest_refresh_at" => now + 1800
      })
    )
  end
end
