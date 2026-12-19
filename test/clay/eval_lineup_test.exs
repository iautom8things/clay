defmodule Clay.EvalLineupTest do
  # shared: application config agent_backends, claude, claude_model, codex and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :eval
  @moduletag :integration

  import ExUnit.CaptureIO
  alias Clay.{Eval, History, Projects, Scene}
  alias Clay.Eval.{Run, Scenario}

  setup do
    tmp = Path.join(System.tmp_dir!(), "clay_lineup_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "workspace"))

    keys = [
      :workspace,
      :claude,
      :codex,
      :claude_model,
      :codex_config,
      :agent_backends,
      :eval_scenarios_dir
    ]

    previous = Enum.map(keys, &{&1, Application.fetch_env(:clay, &1)})
    Application.put_env(:clay, :workspace, Path.join(tmp, "workspace"))
    Application.put_env(:clay, :eval_scenarios_dir, Path.join(tmp, "evals"))
    Application.put_env(:clay, :agent_backends, ~w(claude codex))

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(previous)
      Clay.TestTasks.settle_and_rm_rf!(tmp)
    end)

    %{tmp: tmp}
  end

  @tag spec: "agents.eval_lineup.parser"
  test "lineup parser accepts choices and refuses malformed or conflicting flags" do
    for {value, count} <- [
          {"claude", 1},
          {"claude:claude-haiku-5-5:low,codex", 2},
          {"claude:claude-sonnet-5-5", 1}
        ] do
      assert {:ok, options} = Eval.parse(["--lineup", value, "--only", "a,b", "--runs", "2"])
      assert length(options[:lineup]) == count
      assert options[:only] == ["a", "b"]
      assert options[:runs] == 2
    end

    for args <- [
          ["--lineup", ""],
          ["--lineup", "claude,"],
          ["--lineup", "unknown"],
          ["--lineup", "claude::low"],
          ["--lineup", "claude:a:b:c"],
          ["--lineup", "claude:missing"],
          ["--lineup", "claude:claude-haiku-5-5:missing"],
          ["--lineup", "claude,claude"],
          ["--lineup", "claude", "--backend", "claude"],
          ["--lineup", "claude", "--model", "haiku"],
          ["--lineup", "codex", "--reasoning-effort", "low"],
          ["--lineup", "codex", "--provider", "openrouter"],
          ["--lineup", "claude", "--runs", "0"]
        ] do
      assert {:error, reason} = Eval.parse(args), inspect(args)
      assert is_binary(reason)
    end
  end

  @tag spec: "agents.eval_lineup.runs"
  test "parallel entries keep choices on every turn and report a comparison with totals", %{
    tmp: tmp
  } do
    claude = Path.join(tmp, "claude")
    codex = Path.join(tmp, "codex")

    fake_cli(claude, [
      %{"type" => "system", "subtype" => "init", "session_id" => "claude-lineup"},
      Clay.FakeAgentCLI.called("look", %{}),
      Clay.FakeAgentCLI.said("Ready."),
      %{
        "type" => "result",
        "is_error" => false,
        "usage" => %{"input_tokens" => 100, "output_tokens" => 10},
        "total_cost_usd" => 0.01
      }
    ])

    fake_cli(codex, [
      %{"type" => "thread.started", "thread_id" => "codex-lineup"},
      %{
        "type" => "item.started",
        "item" => %{
          "type" => "mcp_tool_call",
          "id" => "tool",
          "tool" => "look",
          "arguments" => %{}
        }
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 100, "output_tokens" => 10}}
    ])

    Application.put_env(:clay, :claude, claude)
    Application.put_env(:clay, :codex, codex)
    Application.put_env(:clay, :claude_model, "legacy-claude")

    Application.put_env(:clay, :codex_config, %{
      "model" => "legacy-codex",
      "model_reasoning_effort" => "ultra"
    })

    lineup = "claude:claude-haiku-5-5:low,codex:gpt-6.1-sol:low,codex:gpt-6.1-sol:high"
    directory = Path.join(tmp, "scenarios")
    File.mkdir_p!(directory)

    File.write!(
      Path.join(directory, "cube.json"),
      Jason.encode!(%{
        "turns" => ["Go.", "Continue."],
        "metadata" => %{"picked" => %{"entry" => "codex:gpt-6.1-sol:high"}}
      })
    )

    assert {:ok, options} = Eval.parse(["--lineup", lineup, "--runs", "2", "--parallel", "3"])

    capture_io(fn ->
      assert {:ok, result} =
               Eval.run(
                 options ++
                   [
                     scenarios: directory,
                     results: Path.join(tmp, "results"),
                     mcp: &offline/3,
                     keep: true
                   ]
               )

      send(self(), {:result, result})
    end)

    assert_received {:result, result}
    assert result.passed?
    assert length(result.runs) == 6
    assert length(Enum.uniq_by(result.runs, & &1["slug"])) == 6

    for run <- result.runs do
      project = Projects.get!(run["slug"])
      assert run["turns"] == 2
      assert run["tool_calls"] == %{"look" => 2}
      args = File.read!(Path.join(project.dir, "args.txt"))
      refute args =~ "legacy-"
      refute args =~ "ultra"

      if run["backend"] == "claude" do
        assert project.agent_settings == %{
                 "claude" => %{"model" => "claude-haiku-5-5", "effort" => "low"}
               }

        assert length(Regex.scan(~r/--model\nclaude-haiku-5-5\n--effort\nlow/, args)) == 2
        assert args =~ "--resume\nclaude-lineup"
      else
        effort = List.last(String.split(run["lineup_entry"], ":"))

        assert project.agent_settings == %{
                 "codex" => %{"model" => "gpt-6.1-sol", "effort" => effort}
               }

        assert length(Regex.scan(~r/-m\ngpt-6.1-sol/, args)) == 2
        assert args =~ ~s(model_reasoning_effort="#{effort}")
        assert args =~ "resume\ncodex-lineup"
      end
    end

    assert Application.get_env(:clay, :claude_model) == "legacy-claude"
    assert Application.get_env(:clay, :codex_config)["model"] == "legacy-codex"
    json = result.dir |> Path.join("report.json") |> File.read!() |> Jason.decode!()
    assert json["backend"] == "lineup"
    assert json["comparison"]["columns"] == String.split(lineup, ",")
    assert [%{"scenario" => "cube", "cells" => cells}] = json["comparison"]["rows"]

    for entry <- String.split(lineup, ",") do
      assert cells[entry]["passes"] == 2
      assert cells[entry]["runs"] == 2
      assert cells[entry]["tool_calls"] == 4
      assert json["comparison"]["totals"][entry] == cells[entry]
    end

    md = File.read!(Path.join(result.dir, "report.md"))

    assert md =~
             "| scenario | claude:claude-haiku-5-5:low | codex:gpt-6.1-sol:low | codex:gpt-6.1-sol:high |"

    assert md =~ "you picked codex:gpt-6.1-sol:high"
    assert md =~ "| **Total** | pass (2/2)"
    assert md =~ "4 calls"
    assert md =~ "## cube #1: pass"

    for run <- result.runs do
      row = "| cube · #{run["lineup_entry"]} | #{run["run"]} | pass |"
      assert md =~ row
      assert result.summary =~ row
    end

    assert File.regular?(Path.join(result.dir, "sheet.png"))
  end

  @tag spec: "agents.eval_lineup.export"
  test "round export uses the fork revision, survives edits and refuses overwrites", %{tmp: tmp} do
    {:ok, parent} = Projects.create("comparison_source")
    File.mkdir_p!(Path.join(parent.dir, "sources"))

    File.write!(
      Path.join(parent.dir, "box.scad"),
      "include <sources/dimensions.scad>\ncube(width);"
    )

    File.write!(Path.join(parent.dir, "sources/dimensions.scad"), "width=20;")

    scene = %{
      "version" => 1,
      "objects" => [
        %{"id" => "box", "role" => "part", "source" => %{"type" => "scad", "file" => "box.scad"}}
      ]
    }

    assert :ok = Scene.replace_file(parent, Jason.encode!(scene))
    assert {:ok, revision} = History.checkpoint(parent, "Before comparing", "user")
    File.write!(Path.join(parent.dir, "box.scad"), "cube(99);")
    File.write!(Path.join(parent.dir, "sources/dimensions.scad"), "width=99;")
    File.mkdir_p!(Clay.Project.media_dir(parent))
    File.write!(Path.join(Clay.Project.media_dir(parent), "photo.png"), "image")

    round = %{
      id: Ecto.UUID.generate(),
      project_id: parent.id,
      request: "Make the box taller.",
      baseline: %{"revision" => revision["n"]},
      images: [".clay/media/photo.png"],
      picked_proposal_id: "winner",
      proposals: [%{id: "winner", backend: "codex", model: "gpt-6.1-sol", effort: "high"}]
    }

    assert {:ok, scenario} = Scenario.from_round(round, "taller_box")
    assert scenario.file == Path.join(tmp, "evals/taller_box.json")
    assert scenario.turns == [round.request]
    assert File.read!(scenario.setup["files"]["box.scad"]) =~ "cube(width)"
    assert File.read!(scenario.setup["files"]["sources/dimensions.scad"]) == "width=20;"
    assert scenario.setup["scene"] == scene
    assert scenario.metadata["picked"]["entry"] == "codex:gpt-6.1-sol:high"
    assert scenario.expect["watertight"]
    assert scenario.expect["printable"]["try_rotations"]

    assert {"First", _} =
             Scenario.answer(scenario, %{"text" => "Which?", "options" => ["First", "Second"]})

    assert {:ok, [^scenario]} = Scenario.load_all(Path.dirname(scenario.file), nil, Eval.root())

    {:ok, target} = Projects.create("replayed")

    assert {:ok, [_image], nil, []} =
             Run.setup(target, scenario.setup, fn _, _, _ -> {:ok, "rendered"} end)

    assert File.read!(Path.join(target.dir, "sources/dimensions.scad")) == "width=20;"
    assert {:ok, replay} = Scene.read(target)
    assert Enum.map(replay.objects, & &1.id) == ["box"]
    assert File.read!(Path.join(parent.dir, "box.scad")) == "cube(99);"

    assert {:error, "An eval named taller_box already exists. Choose another name."} =
             Scenario.from_round(round, "taller_box")

    assert {:ok, ^scenario} = Scenario.load(scenario.file, Eval.root())

    for {name, reason} <- [
          {"../escape",
           "Use 1 to 80 lowercase letters, numbers or underscores for the eval name."},
          {"Bad Name",
           "Use 1 to 80 lowercase letters, numbers or underscores for the eval name."},
          {"", "Use 1 to 80 lowercase letters, numbers or underscores for the eval name."},
          {nil, "Choose a comparison and a valid eval name."}
        ] do
      assert {:error, ^reason} = Scenario.from_round(round, name)
    end

    for {name, fields, reason} <- [
          {"bad_parent", %{project_id: "not-a-uuid"},
           "The comparison has no valid parent project."},
          {"empty_request", %{request: " "}, "The comparison has no request to replay."},
          {"outside_image", %{images: ["../escape.png"]},
           "Could not save the eval: no match of right hand side value:\n\n    :error\n"},
          {"unloaded", %{proposals: nil},
           "Load the comparison's proposals before saving it as an eval."}
        ] do
      assert {:error, ^reason} = Scenario.from_round(Map.merge(round, fields), name)
      refute File.exists?(Path.join(tmp, "evals/#{name}.json"))
    end

    File.rm_rf!(History.dir(parent))
    assert {:error, message} = Scenario.from_round(round, "pruned")
    assert message =~ "no longer available"
  end

  @tag :openscad
  @tag timeout: to_timeout(minute: 2)
  @tag spec: "agents.eval_lineup.export"
  test "a saved round rejects a read-only turn even when its starting geometry passes", %{
    tmp: tmp
  } do
    {:ok, parent} = Projects.create("printable_parent")

    scene = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "box",
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}
        }
      ]
    }

    assert :ok = Scene.replace_file(parent, Jason.encode!(scene))
    assert {:ok, revision} = History.checkpoint(parent, "Before comparing", "user")

    assert {:ok, scenario} =
             Scenario.from_round(round(parent, revision, "Make the box taller."), "taller_cube")

    cli = Path.join(tmp, "read_only")

    fake_cli(cli, [
      %{"type" => "system", "subtype" => "init", "session_id" => "read-only"},
      Clay.FakeAgentCLI.called("scene", %{}),
      Clay.FakeAgentCLI.said("The box is already tall enough."),
      %{"type" => "result", "is_error" => false}
    ])

    Application.put_env(:clay, :claude, cli)

    result =
      Run.run(scenario, 1,
        slug: "read_only_replay",
        backend: "claude",
        mcp: &in_process/3,
        out: Path.join(tmp, "noop_results"),
        keep: true
      )

    assert result["error"] == nil
    refute result["passed"]
    assert result["tool_calls"] == %{"scene" => 1}
    assert [%{"check" => "tweak_through_draft"}] = Enum.reject(result["checks"], & &1["pass"])
  end

  @tag spec: "agents.eval_lineup.export"
  test "saved plugin inputs retain full referenced run folders and can plan a rerun", %{tmp: tmp} do
    alias Clay.Plugins.{Run, Runs}
    run_id = "20261004-120000-texture-ab12"
    relative = Runs.rel(run_id)

    for kind <- ~w(derived mesh) do
      {:ok, parent} = Projects.create("#{kind}_plugin_parent")

      files = %{
        "run.json" =>
          Jason.encode!(%{
            "id" => run_id,
            "plugin" => "texture",
            "status" => "ok",
            "mode" => "derive",
            "args" => %{"inputs" => %{"object" => "lid"}, "params" => %{"depth" => 0.6}},
            "placed" => %{"object" => "lid", "added" => []}
          }),
        "request.json" => "{}",
        "in/lid.stl" => "solid original\nendsolid original\n",
        "out/lid.stl" => "solid textured\nendsolid textured\n",
        "work/settings.json" => "{\"depth\":0.6}"
      }

      for {file, content} <- files do
        target = Path.join([parent.dir, relative, file])
        File.mkdir_p!(Path.dirname(target))
        File.write!(target, content)
      end

      File.mkdir_p!(Clay.Project.path(parent, "objects"))
      File.write!(Clay.Project.path(parent, "objects/lid.stl"), files["out/lid.stl"])
      File.write!(Path.join(parent.dir, "lid.scad"), "cube([20,20,3]);")
      source = if kind == "derived", do: ".clay/objects/lid.stl", else: "#{relative}/out/lid.stl"
      lid = %{"id" => "lid", "role" => "part", "source" => %{"type" => "mesh", "file" => source}}

      lid =
        if kind == "derived",
          do:
            Map.put(lid, "derived", %{
              "from" => "lid_src",
              "plugin" => "texture",
              "run" => run_id,
              "output" => "mesh"
            }),
          else: lid

      scene = %{
        "version" => 1,
        "objects" => [
          lid,
          %{
            "id" => "lid_src",
            "role" => "source",
            "parent" => "lid",
            "source" => %{"type" => "scad", "file" => "lid.scad"}
          }
        ]
      }

      assert :ok = Scene.replace_file(parent, Jason.encode!(scene))

      if kind == "derived",
        do:
          assert({:ok, _} = Run.plan(parent, %{"rerun" => "lid", "params" => %{"depth" => 0.8}}))

      assert {:ok, revision} = History.checkpoint(parent, "Before comparing", "user")
      assert :ok = Scene.replace_file(parent, Jason.encode!(%{"version" => 1, "objects" => []}))
      unused = Clay.Project.path(parent, "plugins/runs/20261004-120001-texture-ab13/run.json")
      File.mkdir_p!(Path.dirname(unused))
      File.write!(unused, "{}")
      saved_round = round(parent, revision, "Make the knurl deeper.")
      assert {:ok, scenario} = Scenario.from_round(saved_round, "#{kind}_plugin")
      assert {:ok, scenario} = Scenario.load(scenario.file, Eval.root())
      {:ok, replay} = Projects.create("#{kind}_plugin_replay")

      assert {:ok, [], nil, []} =
               Clay.Eval.Run.setup(replay, scenario.setup, fn _, _, _ -> {:ok, "rendered"} end)

      for {file, content} <- files do
        assert File.read!(Path.join([replay.dir, relative, file])) == content
      end

      assert Runs.get(replay, run_id) == Runs.get(parent, run_id)
      refute File.exists?(Path.join(replay.dir, Path.relative_to(unused, parent.dir)))

      if kind == "derived" do
        assert {:ok, plan} = Run.plan(replay, %{"rerun" => "lid", "params" => %{"depth" => 0.8}})
        assert plan.rerun_of == run_id
        assert plan.params["depth"] == 0.8

        assert :ok =
                 File.ln_s(
                   Path.join(tmp, "outside"),
                   Path.join([parent.dir, relative, "work", "unsafe"])
                 )

        assert {:error,
                "Could not save the eval: Plugin run input .clay/plugins/runs/20261004-120000-texture-ab12/work/unsafe is missing or unsafe to copy."} =
                 Scenario.from_round(saved_round, "unsafe_run")

        refute File.exists?(Path.join(tmp, "evals/unsafe_run.json"))
      end
    end
  end

  @tag spec: "agents.eval_lineup.runs"
  test "an agent failure stays failed even when geometry checks pass", %{tmp: tmp} do
    cli = Path.join(tmp, "failed")
    fake_cli(cli, [%{"type" => "result", "is_error" => true, "result" => "Plan exhausted"}])
    Application.put_env(:clay, :claude, cli)
    directory = Path.join(tmp, "failure_scenario")
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "failure.json"), Jason.encode!(%{"turns" => ["Go."]}))

    capture_io(fn ->
      assert {:ok, result} =
               Eval.run(
                 lineup: "claude",
                 scenarios: directory,
                 results: Path.join(tmp, "failed_results"),
                 mcp: &offline/3
               )

      refute result.passed?
      assert [%{"passed" => false, "error" => error, "kept" => kept}] = result.runs
      assert error =~ "Plan exhausted"
      assert File.dir?(kept)
      assert result.summary =~ "**FAIL** (0/1)"
      assert result.summary =~ "usage unavailable"
    end)
  end

  @tag spec: "agents.eval_lineup.runs"
  test "a scoring failure retains the money and calls already observed", %{tmp: tmp} do
    cli = Path.join(tmp, "scoring_failure")

    fake_cli(cli, [
      Clay.FakeAgentCLI.called("look", %{}),
      %{
        "type" => "result",
        "is_error" => false,
        "usage" => %{"input_tokens" => 100, "output_tokens" => 10},
        "total_cost_usd" => 0.01
      }
    ])

    Application.put_env(:clay, :claude, cli)
    directory = Path.join(tmp, "scoring_scenario")
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "scoring.json"), Jason.encode!(%{"turns" => ["Go."]}))

    capture_io(fn ->
      assert {:ok, result} =
               Eval.run(
                 lineup: "claude",
                 scenarios: directory,
                 results: Path.join(tmp, "scoring_results"),
                 mcp: fn _, _, _ -> raise "scorer unavailable" end
               )

      refute result.passed?
      assert [run] = result.runs
      assert run["error"] =~ "scorer unavailable"
      assert run["estimated_cost_usd"] == 0.01
      assert run["tool_calls"] == %{"look" => 1}
      assert run["usage"]["ordinary_input"] == 100
      assert result.summary =~ "**FAIL** (0/1)"
      assert result.summary =~ "$0.010000"
    end)
  end

  @tag spec: ["agents.eval_lineup.export", "agents.proposals_mixed_pick.backend_verdict"]
  test "mixed and legacy whole verdicts export independently and malformed provenance refuses", %{
    tmp: tmp
  } do
    {:ok, parent} = Projects.create("Saved mixed verdict")
    {:ok, revision} = History.checkpoint(parent, "Before round", "user")
    saved = round(parent, revision, "Take the base and latch.")
    a = Ecto.UUID.generate()
    b = Ecto.UUID.generate()

    saved =
      Map.merge(saved, %{
        proposals: [%{id: a, backend: "claude", model: nil, effort: nil}],
        picked_proposal_id: a
      })

    parts = %{
      "base" => %{
        "contender" => a,
        "snapshot" => String.duplicate("a", 64),
        "inputs" => %{"base.scad" => "hash-a"}
      },
      "latch" => %{
        "contender" => b,
        "snapshot" => String.duplicate("b", 64),
        "inputs" => %{"latch.scad" => "hash-b"}
      }
    }

    verdict = %{"kind" => "mixed", "choices" => %{"base" => a, "latch" => b}, "parts" => parts}
    mixed = Map.merge(saved, %{picked_proposal_id: nil, pick_data: verdict})
    assert {:ok, scenario} = Clay.Eval.RoundScenario.save(mixed, "mixed_verdict")
    assert scenario.metadata["picked"] == nil
    assert scenario.metadata["verdict"] == verdict
    assert {:ok, reloaded} = Scenario.load(scenario.file, Path.join(tmp, "evals"))
    assert reloaded.metadata == scenario.metadata
    assert {:ok, legacy} = Scenario.from_round(saved, "whole_verdict")
    assert legacy.metadata["picked"]["entry"] == "claude"
    assert legacy.metadata["verdict"] == nil
    File.write!(Path.join(parent.dir, parent.main), "cube(99);")
    assert File.read!(scenario.setup["files"][parent.main]) != "cube(99);"
    json = Jason.decode!(File.read!(scenario.file))
    invalid = put_in(json, ["metadata", "verdict", "parts"], %{})
    file = Path.join(tmp, "evals/invalid_verdict.json")
    File.write!(file, Jason.encode!(Map.put(invalid, "name", "invalid_verdict")))
    assert {:error, reason} = Scenario.load(file, Path.join(tmp, "evals"))
    assert reason =~ "metadata.verdict"
  end

  @tag spec: "agents.eval_lineup.export"
  test "scenario loading returns validation errors for non-object metadata", %{tmp: tmp} do
    file = Path.join(tmp, "invalid_metadata.json")

    for metadata <- ["mistyped", [], ["verdict"], 42, true, false] do
      File.write!(file, Jason.encode!(%{"turns" => ["Build"], "metadata" => metadata}))
      assert {:error, reason} = Scenario.load(file, tmp)
      assert reason == "invalid_metadata.json: metadata must be an object"
    end
  end

  defp fake_cli(file, events) do
    lines = Enum.map_join(events, "\n", &Jason.encode!/1)

    File.write!(
      file,
      "#!/bin/sh\nprintf '%s\\n' \"$@\" >> args.txt\ncat <<'EVENTS'\n#{lines}\nEVENTS\n"
    )

    File.chmod!(file, 0o755)
  end

  defp round(parent, revision, request),
    do: %{
      id: Ecto.UUID.generate(),
      project_id: parent.id,
      request: request,
      baseline: %{"revision" => revision["n"]},
      images: [],
      proposals: [],
      picked_proposal_id: nil
    }

  defp in_process(project, tool, args) do
    tool
    |> Clay.MCP.Tools.call(args, project.slug)
    |> Jason.encode!()
    |> Jason.decode!()
    |> Clay.Eval.MCP.result()
  end

  defp offline(_, _, _), do: {:error, "offline"}
end
