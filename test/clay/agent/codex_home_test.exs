defmodule Clay.Agent.CodexHomeTest do
  # CODEX_HOME is <project>/.clay/codex, which a turn's agent can write. Codex loads
  # $CODEX_HOME/.env at startup, even with --ignore-user-config, and its values override
  # the environment Clay gives it: a turn must not leave one for the next.
  # shared: application config chatgpt, codex_config, hosted, local and related settings is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.Agent.Codex
  alias Clay.Agent.Codex.{ChatGPTPlan, Hosted}
  alias Clay.Gates.FakeOpenAI
  alias Clay.Project

  @moduletag :tmp_dir
  @keys [:hosted, :role, :local, :chatgpt, :codex_config]

  setup %{tmp_dir: tmp_dir} do
    original = Map.new(@keys, &{&1, Application.fetch_env(:clay, &1)})

    on_exit(fn ->
      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    project = %Project{slug: "home", dir: Path.join(tmp_dir, "project")}
    File.mkdir_p!(project.dir)
    %{project: project}
  end

  for driver <- [:gateway, :plan] do
    test "#{driver}: a .env, a link or a folder, locked or not, left at CODEX_HOME/.env is gone before a turn",
         %{project: project, tmp_dir: tmp_dir} do
      dotenv = Path.join(Hosted.home(project), ".env")
      outside = Path.join(tmp_dir, "outside.env")
      File.write!(outside, "CLAY_CHATGPT_ACCESS_TOKEN=planted\n")

      plants = [
        fn -> File.write!(dotenv, "PATH=/work/projects/bin\nLD_PRELOAD=/work/x.so\n") end,
        fn -> File.ln_s!(outside, dotenv) end,
        fn -> File.mkdir_p!(Path.join(dotenv, "nested")) end,
        fn -> lock_folder(dotenv) end
      ]

      for plant <- plants do
        File.mkdir_p!(Hosted.home(project))
        plant.()
        {_args, env} = prepare(unquote(driver), project, "fixture-credential")
        assert {"CODEX_HOME", Hosted.home(project)} in env
        assert File.lstat(dotenv) == {:error, :enoent}
      end

      # A link is removed, never followed.
      assert File.read!(outside) == "CLAY_CHATGPT_ACCESS_TOKEN=planted\n"
    end
  end

  test "a .env Clay can't remove stops the turn", %{project: project} do
    home = Hosted.home(project)
    File.mkdir_p!(home)
    File.write!(Path.join(home, ".env"), "CLAY_CHATGPT_ACCESS_TOKEN=planted\n")
    File.chmod!(home, 0o500)
    on_exit(fn -> File.chmod(home, 0o700) end)

    for driver <- [:gateway, :plan] do
      assert_raise File.Error, ~r/permission denied/, fn ->
        prepare(driver, project, "fixture-credential")
      end
    end
  end

  # The control turn starts Codex with the .env planted after Clay prepared the turn, so
  # it shows this Codex loads it; the other plants it before, as a previous turn would.
  @tag :codex
  @tag :isolated_codex
  @tag timeout: to_timeout(minute: 2)
  test "a planted .env changes nothing in a real Codex turn, and would without Clay's removal",
       %{project: project} do
    provider = start_supervised!({FakeOpenAI, owner: self(), mode: :scripted})
    url = "http://127.0.0.1:#{FakeOpenAI.port(provider)}/v1"
    Application.put_env(:clay, :codex_config, %{"mcp_servers.clay.enabled" => false})

    Application.put_env(
      :clay,
      :chatgpt,
      Keyword.put(Application.get_env(:clay, :chatgpt, []), :api_url, url)
    )

    for {driver, key} <- [gateway: "CLAY_SESSION_CAPABILITY", plan: "CLAY_CHATGPT_ACCESS_TOKEN"] do
      dotenv = Path.join(Hosted.home(project), ".env")
      plant = fn -> File.write!(dotenv, "#{key}=planted-credential\n") end

      control = turn(project, driver, url, after_prepare: plant)
      assert {"authorization", "Bearer planted-credential"} in control

      plant.()
      assert {"authorization", "Bearer fixture-credential"} in turn(project, driver, url)
      refute File.exists?(dotenv)
    end
  end

  defp prepare(:gateway, project, credential) do
    as(:gateway)

    Hosted.prepare(project,
      gateway_url: "https://gateway.clay.internal/v1",
      capability: credential
    )
  end

  defp prepare(:plan, project, credential) do
    as(:plan)
    ChatGPTPlan.prepare(project, credential)
  end

  # A hosted worker's turn goes to the gateway; Clay Local's to the owner's plan.
  defp as(:gateway) do
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :role, :worker)
  end

  defp as(:plan) do
    Application.put_env(:clay, :hosted, false)
    Application.put_env(:clay, :role, :control)
    Application.put_env(:clay, :local, true)
  end

  # One real `codex exec` turn against the fake; returns the Responses request's headers.
  defp turn(project, driver, url, opts \\ []) do
    credentials =
      case driver do
        :gateway -> [gateway_url: url, capability: "fixture-credential"]
        :plan -> [chatgpt_access_token: "fixture-credential"]
      end

    as(driver)
    {exe, args, env} = Codex.build(project, "Make a box", nil, [], credentials)
    if after_prepare = opts[:after_prepare], do: after_prepare.()
    parent = self()
    stderr = Path.join(project.dir, "cli-stderr")

    pid =
      start_supervised!(
        {Task,
         fn ->
           result =
             Clay.Process.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" < /dev/null), exe | args],
               env: env,
               cd: project.dir,
               timeout: to_timeout(second: 30),
               stderr: stderr
             )

           send(parent, {:cli_result, self(), result})
         end},
        id: make_ref()
      )

    receive do
      {:openai_request, request, id, "/v1/responses", _body, headers} ->
        send(request, {:openai_response, id, [message()]})
        assert_receive {:cli_result, ^pid, {_output, 0}}, to_timeout(second: 20)
        headers

      {:cli_result, ^pid, result} ->
        flunk("CLI exited before requesting the fake: #{inspect(result)} #{File.read!(stderr)}")
    after
      to_timeout(second: 35) -> flunk("CLI sent no request to the fake")
    end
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

  # What a turn's `mkdir -p path/nested; chmod 0 path/nested path` leaves.
  defp lock_folder(path) do
    nested = Path.join(path, "nested")
    File.mkdir_p!(nested)
    for folder <- [nested, path], do: File.chmod!(folder, 0)
    on_exit(fn -> for folder <- [path, nested], do: File.chmod(folder, 0o700) end)
  end
end
