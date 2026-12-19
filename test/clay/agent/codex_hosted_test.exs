defmodule Clay.Agent.CodexHostedTest do
  # shared: application config codex_config, hosted is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.Agent.Codex
  alias Clay.Project

  @moduletag :codex

  setup do
    hosted = Application.fetch_env!(:clay, :hosted)
    codex_config = Application.fetch_env!(:clay, :codex_config)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay-codex-probe-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)

    on_exit(fn ->
      Application.put_env(:clay, :hosted, hosted)
      Application.put_env(:clay, :codex_config, codex_config)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{tmp: tmp, project: %Project{slug: "probe", dir: tmp}}
  end

  @tag timeout: 120_000
  test "hosted tools override eval config, inherited v2 and a saved multi-agent session", %{
    tmp: tmp,
    project: project
  } do
    Application.put_env(:clay, :hosted, false)

    Application.put_env(:clay, :codex_config, %{
      "model" => "gpt-5.4",
      "model_reasoning_effort" => "medium"
    })

    {:ok, {exe, seed, _}} = Codex.command(project, "probe", nil, [])
    Application.put_env(:clay, :hosted, true)

    Application.put_env(:clay, :codex_config, %{
      "web_search" => "live",
      "features.multi_agent" => true,
      "features.multi_agent_v2" => true,
      "agents.enabled" => true
    })

    {:ok, {^exe, hosted, _}} = Codex.command(project, "probe", "probe-session", [])
    script = Path.expand("../../support/codex_hosted_probe.py", __DIR__)

    assert {output, 0} =
             Clay.Process.cmd(
               "python3",
               [script, exe, Jason.encode!(seed), Jason.encode!(hosted)],
               cd: tmp,
               env: [{"CODEX_HOME", Path.join(tmp, "codex")}],
               timeout: to_timeout(second: 100)
             )

    result = Jason.decode!(output)
    assert "spawn_agent" in result["seed"]
    assert "web_search" in result["seed"]

    for phase <- ~w(fresh resumed) do
      refute Enum.any?(
               result[phase],
               &(&1 in ~w(collaboration spawn_agent send_message send_input resume_agent wait_agent close_agent web_search))
             )
    end
  end
end
