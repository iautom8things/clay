defmodule Clay.Agent.CatalogTest do
  # shared: application config claude_model, codex_config, hosted is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.Agent.{Catalog, Claude, Codex, Usage}
  alias Clay.Project

  @moduletag :tmp_dir
  @moduletag spec: "clay.model_choice.catalog"

  setup %{tmp_dir: tmp} do
    home = System.get_env("CODEX_HOME")

    claude_home = System.get_env("CLAUDE_CONFIG_DIR")
    System.put_env("CLAUDE_CONFIG_DIR", tmp)

    originals =
      for key <- [:claude_model, :codex_config, :hosted],
          do: {key, Application.fetch_env(:clay, key)}

    System.put_env("CODEX_HOME", tmp)
    Application.delete_env(:clay, :claude_model)
    Application.put_env(:clay, :codex_config, %{})
    Application.put_env(:clay, :hosted, false)

    on_exit(fn ->
      if home, do: System.put_env("CODEX_HOME", home), else: System.delete_env("CODEX_HOME")

      if claude_home,
        do: System.put_env("CLAUDE_CONFIG_DIR", claude_home),
        else: System.delete_env("CLAUDE_CONFIG_DIR")

      Clay.FakeAgentCLI.restore_env(originals)
    end)

    %{project: %Project{slug: "probe", dir: tmp}}
  end

  test "an unavailable app-server uses the fixed fallback" do
    assert [%{id: "gpt-6.1-sol"} | _] = rows = Catalog.models("codex")
    assert Enum.find(rows, &(&1.id == "gpt-6-luna")).efforts == ~w(low medium high xhigh max)

    assert Enum.map(Catalog.models("claude"), & &1.id) ==
             ~w(claude-opus-5-5 claude-sonnet-5-5 claude-fable-5-2 claude-fable-5-1 claude-haiku-5-5)
  end

  test "choices drop malformed values, preserve explicit safe models and effort on Default", %{
    project: project
  } do
    for {stored, expected} <- [
          {nil, %{model: nil, effort: nil}},
          {%{"codex" => false}, %{model: nil, effort: nil}},
          {%{"codex" => %{"model" => "--bad"}}, %{model: nil, effort: nil}},
          {%{"codex" => %{"model" => "retired", "effort" => "low"}},
           %{model: "retired", effort: "low"}},
          {%{"codex" => %{"effort" => "high"}}, %{model: nil, effort: "high"}},
          {%{"codex" => %{"model" => "gpt-6-luna", "effort" => "ultra"}},
           %{model: "gpt-6-luna", effort: nil}}
        ] do
      assert Catalog.choice(%{project | agent_settings: stored}, "codex") == expected
    end

    project = %{
      project
      | agent_settings: %{"antigravity" => %{"model" => "gemini-new", "effort" => "high"}}
    }

    if Catalog.models("antigravity") == [] do
      assert Catalog.choice(project, "antigravity") == %{model: "gemini-new", effort: "high"}
    end

    for {model, effort, reason} <- [
          {"gpt-6-luna", "ultra", "Choose an effort this model supports."},
          {"unknown", "low", "Choose a model from the list."},
          {[], %{}, "Choose a model from the list."},
          {nil, "bogus", "Choose an effort this model supports."}
        ] do
      assert {:error, ^reason} = Catalog.validate("codex", model, effort)
    end

    assert Catalog.validate("codex", nil, "low") == {:ok, %{"effort" => "low"}}
    assert Catalog.validate("codex", "", "") == {:ok, %{}}
  end

  @tag spec: "clay.model_choice.commands"
  test "new and resumed commands carry choices, eval overrides win, hosted ignores stored choices",
       %{project: project} do
    for {backend, module, model} <- [
          {"claude", Claude, "claude-haiku-5-5"},
          {"codex", Codex, "gpt-6-luna"}
        ],
        session <- [nil, "saved-session"] do
      chosen = %{
        project
        | agent_backend: backend,
          agent_settings: %{backend => %{"model" => model, "effort" => "low"}}
      }

      {:ok, {_, args, _}} = module.command(chosen, "ok", session, [])
      assert model in args

      assert if(backend == "claude",
               do: "low" in args,
               else: ~s(model_reasoning_effort="low") in args
             )

      unlisted = %{
        chosen
        | agent_settings: %{backend => %{"model" => "claude-fable-5-2", "effort" => "low"}}
      }

      {:ok, {_, args, _}} = module.command(unlisted, "ok", session, [])
      assert "claude-fable-5-2" in args

      malformed = %{
        chosen
        | agent_settings: %{backend => %{"model" => "--bad", "effort" => "bad"}}
      }

      {:ok, {_, args, _}} = module.command(malformed, "ok", session, [])
      refute "--bad" in args
      refute "--effort" in args
      refute ~s(model_reasoning_effort="low") in args

      if backend == "claude" do
        assert "default" in args == not is_nil(session)
      end

      Application.put_env(:clay, :hosted, true)
      {:ok, {_, args, _}} = module.command(chosen, "ok", session, [])
      refute model in args
      refute "--effort" in args
      refute ~s(model_reasoning_effort="low") in args
      refute "default" in args
      Application.put_env(:clay, :hosted, false)

      key = if backend == "claude", do: :claude_model, else: :codex_config

      override =
        if backend == "claude",
          do: "eval-model",
          else: %{"model" => "eval-model", "model_reasoning_effort" => "high"}

      Application.put_env(:clay, key, override)
      {:ok, {_, args, _}} = module.command(chosen, "ok", session, [])
      assert "eval-model" in args
      refute model in args
      refute ~s(model_reasoning_effort="low") in args

      if backend == "claude",
        do: refute("--effort" in args),
        else: assert(~s(model_reasoning_effort="high") in args)

      Application.delete_env(:clay, :claude_model)
      Application.put_env(:clay, :codex_config, %{})
    end
  end

  @tag spec: "clay.model_choice.usage"
  test "usage snapshots the choice and never prices another model as Sol", %{project: project} do
    for {model, priced?} <- [{"gpt-6.1-sol", true}, {"gpt-6-luna", true}, {"gpt-6-sol", false}] do
      project = %{
        project
        | agent_backend: "codex",
          agent_settings: %{"codex" => %{"model" => model, "effort" => "low"}}
      }

      summary =
        project
        |> Usage.new(nil)
        |> Usage.put(:turn, Usage.codex(%{"input_tokens" => 100, "output_tokens" => 10}))
        |> Usage.summary("codex")

      assert summary["model"] == model
      assert summary["effort"] == "low"

      assert summary["requested"] == %{
               "backend" => "codex",
               "model" => model,
               "effort" => "low",
               "default" => false
             }

      assert is_number(summary["estimated_cost_usd"]) == priced?
    end
  end

  @tag spec: "clay.model_choice.usage"
  test "Usage keeps requested, passed and runtime-reported model separate and Compare shows truthful runtime model",
       %{project: project} do
    project = %{project | agent_backend: "claude", agent_settings: %{}}

    summary =
      project
      |> Usage.new(nil, ["--effort", "high"])
      |> Usage.put_runtime(%{model: "claude-fable-5-2"})
      |> Usage.put(:turn, Usage.claude(%{"input_tokens" => 10, "output_tokens" => 5}))
      |> Usage.summary("claude")

    assert summary["requested"] == %{
             "backend" => "claude",
             "model" => nil,
             "effort" => nil,
             "default" => true
           }

    assert summary["passed"] == %{"model" => nil, "effort" => "high"}
    assert summary["runtime"] == %{"model" => "claude-fable-5-2", "effort" => nil}
    assert summary["model"] == "claude-fable-5-2"

    proposal = %Clay.Proposals.Proposal{
      backend: "claude",
      model: "claude-opus-5-5",
      effort: "medium",
      metrics: %{"runtime_model" => "claude-fable-5-2"}
    }

    assert ClayWeb.Project.Compare.label(proposal) == "Claude · Fable 5.2 · Medium"
  end

  @tag spec: ["clay.model_choice.usage", "clay.agent_runtime.isolation"]
  test "Claude Default ignores the person's settings and follows its last Default turn", %{
    project: project,
    tmp_dir: tmp
  } do
    opus = Enum.find(Catalog.models("claude"), &(&1.label == "Opus 5.5")).id

    # Clay launches Claude with no settings files, so none of these apply.
    File.write!(
      Path.join(tmp, "settings.json"),
      Jason.encode!(%{
        "model" => "claude-sonnet-5-5",
        "effortLevel" => "xhigh",
        "modelSettings" => %{
          opus => %{"effortLevel" => "xhigh"},
          "claude-haiku-5-5" => %{"effortLevel" => "low"}
        }
      })
    )

    ran = fn model, default ->
      %{"backend" => "claude", "model" => model, "default" => default}
    end

    haiku = ran.("claude-haiku-5-5", true)

    for {usage, expected} <- [
          {[], {opus, "medium"}},
          {[haiku], {"claude-haiku-5-5", "medium"}},
          {[haiku, ran.("claude-sonnet-5-5", false)], {"claude-haiku-5-5", "medium"}},
          {[ran.("../../etc", true)], {opus, "medium"}},
          {[%{haiku | "backend" => "codex"}], {opus, "medium"}}
        ],
        session <- [nil, "saved-session"] do
      summary =
        %{project | agent_usage: usage}
        |> Usage.new(session)
        |> Usage.put(:turn, Usage.claude(%{"input_tokens" => 1, "output_tokens" => 1}))
        |> Usage.summary("claude")

      assert {summary["model"], summary["effort"]} == expected
    end
  end

  @tag spec: "clay.agent_runtime.isolation"
  test "a usage row marks Claude's default only when no flag or ANTHROPIC_MODEL chose", %{
    project: project
  } do
    previous = System.get_env("ANTHROPIC_MODEL")

    on_exit(fn ->
      if previous,
        do: System.put_env("ANTHROPIC_MODEL", previous),
        else: System.delete_env("ANTHROPIC_MODEL")
    end)

    for {env, args, default} <- [
          {nil, [], true},
          {"", [], true},
          {"claude-sonnet-5-5", [], false},
          {"claude-sonnet-5-5", ["--model", "default"], true},
          {nil, ["--model", "claude-haiku-5-5"], false}
        ] do
      if env,
        do: System.put_env("ANTHROPIC_MODEL", env),
        else: System.delete_env("ANTHROPIC_MODEL")

      summary =
        project
        |> Usage.new(nil, args)
        |> Usage.put(:turn, Usage.claude(%{"input_tokens" => 1, "output_tokens" => 1}))
        |> Usage.summary("claude")

      assert summary["default"] == default
    end
  end

  @tag spec: "clay.model_choice.usage"
  test "Codex defaults name and price the configured model on new and resumed commands", %{
    project: project,
    tmp_dir: tmp
  } do
    project = %{project | agent_backend: "codex"}

    counts =
      Usage.codex(%{
        "input_tokens" => 3_000_000,
        "cache_write_input_tokens" => 1_000_000,
        "cached_input_tokens" => 1_000_000,
        "output_tokens" => 1_000_000
      })

    for {model, cost} <- [
          {"gpt-6.1-sol", 14.6},
          {"gpt-6-astra", 73.5},
          {"gpt-6.1-terra", 7.3},
          {"gpt-6-luna", 0.735}
        ] do
      File.write!(
        Path.join(tmp, "config.toml"),
        "model = \"#{model}\"\nmodel_reasoning_effort = 'medium' # saved choice\n[mcp_servers.example]\nmodel = \"ignore-this-table\"\n"
      )

      summary = project |> Usage.new(nil) |> Usage.put(:turn, counts) |> Usage.summary("codex")
      assert summary["model"] == model
      assert summary["effort"] == "medium"
      assert_in_delta summary["estimated_cost_usd"], cost, 1.0e-10

      for session <- [nil, "saved-session"] do
        {:ok, {_, args, _}} = Codex.command(project, "ok", session, [])
        assert model in args
        assert ~s(model_reasoning_effort="medium") in args
      end
    end
  end

  @tag spec: "clay.model_choice.usage"
  test "unresolved and unpriced Codex defaults never inherit Sol's rate", %{
    project: project,
    tmp_dir: tmp
  } do
    project = %{project | agent_backend: "codex"}

    for config <- [
          nil,
          "not TOML",
          <<255>>,
          "model = \"gpt-6.1-sol\"\nprofile = \"other\"\n[profiles.other]\nmodel = \"gpt-6-astra\"",
          "model = 42",
          "[profiles.other]\nmodel = \"gpt-6.1-sol\"",
          "model = \"new-model\""
        ] do
      file = Path.join(tmp, "config.toml")
      if config, do: File.write!(file, config), else: File.rm(file)

      summary =
        project
        |> Usage.new(nil)
        |> Usage.put(:turn, Usage.codex(%{"input_tokens" => 100, "output_tokens" => 10}))
        |> Usage.summary("codex")

      assert summary["estimated_cost_usd"] == nil
    end
  end

  @tag spec: "clay.model_choice.usage"
  test "usage prices the built Codex command even if defaults change before collection", %{
    project: project,
    tmp_dir: tmp
  } do
    project = %{project | agent_backend: "codex"}
    file = Path.join(tmp, "config.toml")
    File.write!(file, "model = \"gpt-6-astra\"\nmodel_reasoning_effort = \"medium\"\n")
    {:ok, {_, args, _}} = Codex.command(project, "ok", nil, [])
    File.write!(file, "model = \"gpt-6.1-terra\"\nmodel_reasoning_effort = \"high\"\n")

    summary =
      project
      |> Usage.new(nil, args)
      |> Usage.put(:turn, Usage.codex(%{"input_tokens" => 100, "output_tokens" => 10}))
      |> Usage.summary("codex")

    assert summary["model"] == "gpt-6-astra"
    assert summary["effort"] == "medium"
    assert_in_delta summary["estimated_cost_usd"], 0.0015, 1.0e-10
  end
end
