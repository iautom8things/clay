defmodule Clay.ProposalsCatalogTest do
  # shared: application config claude_model, codex_config, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  @moduletag :integration
  alias Clay.{Agent, Project, Projects, Proposals}

  setup do
    root = Path.join(System.tmp_dir!(), "clay-proposals-catalog-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, root} = Clay.SafePath.resolve(root, ".")

    env_keys =
      ~w(CODEX_HOME CLAUDE_CONFIG_DIR ANTHROPIC_MODEL ANTHROPIC_DEFAULT_MODEL CLAUDE_CODE_EFFORT_LEVEL)

    env = Map.new(env_keys, &{&1, System.get_env(&1)})

    settings =
      for key <- [:workspace, :claude, :codex, :claude_model, :codex_config],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :workspace, root)
    Application.delete_env(:clay, :claude_model)
    Application.put_env(:clay, :codex_config, %{})
    for key <- env_keys, do: System.delete_env(key)
    codex = Path.join(root, "codex-home")
    claude = Path.join(root, "claude-home")
    for dir <- [codex, claude], do: File.mkdir_p!(dir)
    System.put_env("CODEX_HOME", codex)
    System.put_env("CLAUDE_CONFIG_DIR", claude)

    File.write!(
      Path.join(codex, "config.toml"),
      "model = \"gpt-6-astra\"\nmodel_reasoning_effort = \"medium\"\n"
    )

    File.write!(
      Path.join(claude, "settings.json"),
      Jason.encode!(%{
        "model" => "claude-haiku-5-5",
        "modelSettings" => %{"claude-haiku-5-5" => %{"effortLevel" => "low"}}
      })
    )

    Clay.ProposalCLI.install(root)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Clay.AgentSup),
          id <- Registry.keys(Clay.AgentRegistry, pid),
          {:ok, project} <- [Projects.get(id)],
          String.starts_with?(project.dir, root <> "/"),
          do: DynamicSupervisor.terminate_child(Clay.AgentSup, pid)

      for {key, value} <- env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      for {key, value} <- settings do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      Clay.TestTasks.settle_and_rm_rf!(root)
    end)

    {:ok, project} = Projects.create("Catalog proposal")
    %{project: project}
  end

  @tag spec: "agents.proposals.pick"
  test "lineup choices and resolved CLI defaults become the fork's actual model and effort flags",
       %{project: project} do
    opus = Enum.find(Clay.Agent.Catalog.models("claude"), &(&1.label == "Opus 5.5")).id

    for {sessions, lineup, expected} <- [
          {%{},
           [
             %{backend: "claude", model: nil, effort: nil},
             %{backend: "codex", model: nil, effort: nil}
           ], %{"claude" => {opus, "medium"}, "codex" => {"gpt-6-astra", "medium"}}},
          {%{},
           [
             %{backend: "claude", model: "claude-sonnet-5-5", effort: nil},
             %{backend: "codex", model: "gpt-6-luna", effort: nil}
           ],
           %{"claude" => {"claude-sonnet-5-5", "medium"}, "codex" => {"gpt-6-luna", "medium"}}},
          {%{},
           [
             %{backend: "claude", model: "claude-sonnet-5-5", effort: "high"},
             %{backend: "codex", model: "gpt-6-luna", effort: "low"}
           ], %{"claude" => {"claude-sonnet-5-5", "high"}, "codex" => {"gpt-6-luna", "low"}}},
          {%{"claude" => "existing-parent-conversation"},
           [
             %{backend: "claude", model: nil, effort: nil},
             %{backend: "codex", model: nil, effort: nil}
           ], %{"claude" => {opus, "medium"}, "codex" => {"gpt-6-astra", "medium"}}}
        ] do
      project = Projects.update(project, agent_sessions: sessions)
      assert {:ok, round} = Proposals.start(project, "Make one small cube", lineup)
      Clay.Chat.subscribe(project.id)

      for proposal <- round.proposals do
        {model, effort} = expected[proposal.backend]
        assert proposal.model == model
        assert proposal.effort == effort

        assert proposal.project.agent_settings[proposal.backend] == %{
                 "model" => model,
                 "effort" => effort
               }

        await(fn -> Enum.any?(Clay.Chat.history(proposal.project), &(&1["kind"] == "tool")) end)
        args = Project.path(proposal.project, "test-args.json") |> File.read!() |> Jason.decode!()
        flag = if proposal.backend == "claude", do: "--model", else: "-m"
        assert Enum.at(args, Enum.find_index(args, &(&1 == flag)) + 1) == model

        if proposal.backend == "claude" do
          assert Enum.at(args, Enum.find_index(args, &(&1 == "--effort")) + 1) == effort
        else
          assert "model_reasoning_effort=\"#{effort}\"" in args
        end
      end

      Proposals.stop(project, round.id)

      for proposal <- round.proposals do
        await(fn ->
          saved = Clay.Repo.get!(Clay.Proposals.Proposal, proposal.id)
          Agent.status(proposal.project_id) == :idle and saved.metrics["finished_at"] != nil
        end)
      end
    end
  end

  @tag :last_engine_review
  @tag spec: "agents.proposals.pick"
  test "default lineups resolve configured models and default effort like the next parent turn",
       %{
         project: project
       } do
    opus = Enum.find(Clay.Agent.Catalog.models("claude"), &(&1.label == "Opus 5.5")).id

    File.write!(
      Path.join(System.fetch_env!("CLAUDE_CONFIG_DIR"), "settings.json"),
      Jason.encode!(%{
        "model" => "claude-haiku-5-5",
        "modelSettings" => %{
          "claude-haiku-5-5" => %{"effortLevel" => "low"},
          opus => %{"effortLevel" => "xhigh"}
        }
      })
    )

    # The parent's last Default turn ran Haiku; the settings file above no longer applies.
    usage = [%{"backend" => "claude", "model" => "claude-haiku-5-5", "default" => true}]

    for {settings, sessions, expected} <- [
          {%{}, %{},
           %{"claude" => {"claude-haiku-5-5", "medium"}, "codex" => {"gpt-6-astra", "medium"}}},
          {%{"claude" => %{"model" => opus}}, %{},
           %{"claude" => {opus, "medium"}, "codex" => {"gpt-6-astra", "medium"}}},
          {%{"claude" => %{"model" => "claude-sonnet-5-5", "effort" => "high"}}, %{},
           %{"claude" => {"claude-sonnet-5-5", "high"}, "codex" => {"gpt-6-astra", "medium"}}},
          {%{}, %{"claude" => "existing-parent-conversation"},
           %{"claude" => {"claude-haiku-5-5", "medium"}, "codex" => {"gpt-6-astra", "medium"}}},
          {%{"codex" => %{"model" => "gpt-6-luna"}}, %{},
           %{"claude" => {"claude-haiku-5-5", "medium"}, "codex" => {"gpt-6-luna", "medium"}}}
        ] do
      project = %{
        project
        | agent_settings: settings,
          agent_sessions: sessions,
          agent_usage: usage
      }

      defaults =
        Proposals.default_lineup(project)
        |> Map.new(&{&1.backend, {&1.model, &1.effort}})
        |> Map.take(~w(claude codex))

      assert defaults == expected
    end
  end

  defp await(fun) do
    if fun.() do
      :ok
    else
      receive do
        _ -> await(fun)
      after
        30_000 -> flunk("Expected proposal event did not arrive")
      end
    end
  end
end
