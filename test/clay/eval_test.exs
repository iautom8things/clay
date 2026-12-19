defmodule Clay.EvalTest do
  # The runs swap the workspace and the agent CLI, which are app config.
  # shared: application config agent_backends, agent_turn_timeout, claude, codex and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :eval
  @moduletag :integration

  import ExUnit.CaptureIO

  alias Clay.Eval
  alias Clay.Eval.{MCP, Scenario, Score}

  # Other agents run tests in this checkout at the same time: a directory of our own.
  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "clay_eval_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(tmp) end)
    %{tmp: tmp}
  end

  defp scenario_file(dir, name, map) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{name}.json")
    File.write!(path, Jason.encode!(map))
    path
  end

  describe "AssemblyChecks" do
    alias Clay.Eval.AssemblyChecks

    defp asm_call(name, input \\ %{}, error \\ false),
      do: %{"name" => name, "input" => input, "error" => error}

    test "the last change and the last check, file edits to .scad and orientation saves included" do
      assert AssemblyChecks.last_change_and_check([]) == {nil, nil}

      calls = [
        asm_call("joint"),
        asm_call("check_assembly"),
        asm_call("look"),
        asm_call("print_orientation", %{"object" => "lid"}),
        asm_call("Edit", %{"file_path" => "/p/notes.txt"})
      ]

      # Looking, reporting an orientation and editing a note change nothing.
      assert AssemblyChecks.last_change_and_check(calls) == {0, 1}

      later =
        calls ++
          [
            asm_call("Edit", %{"file_path" => "/p/box.scad"}),
            asm_call("check_assembly", %{}, true)
          ]

      assert AssemblyChecks.last_change_and_check(later) == {5, 1}

      saved = calls ++ [asm_call("print_orientation", %{"object" => "lid", "auto" => true})]
      assert AssemblyChecks.last_change_and_check(saved) == {5, 1}

      copy = asm_call("copy_objects", %{"from" => "a", "to" => "main"})
      check = asm_call("check_assembly")
      draft_check = asm_call("check_assembly", %{"draft" => "a"})

      for {label, calls, want, pass} <- [
            {"copy then main check", [copy, check], {0, 1}, true},
            {"copy then draft check", [copy, draft_check], {0, nil}, false},
            {"copy after check", [check, copy], {1, 0}, false},
            {"draft changed later", [copy, check, asm_call("set_params", %{"draft" => "a"})],
             {0, 1}, true},
            {"draft file changed later",
             [copy, check, asm_call("Edit", %{"file_path" => "/p/.clay/drafts/a/lid.scad"})],
             {0, 1}, true},
            {"copy between drafts",
             [check, asm_call("copy_objects", %{"from" => "a", "to" => "b"})], {nil, 0}, true},
            {"refused main edit", [check, asm_call("set_params", %{}, true)], {nil, 0}, true},
            {"blank means main", [copy, asm_call("check_assembly", %{"draft" => "null"})], {0, 1},
             true}
          ] do
        assert AssemblyChecks.last_change_and_check(calls) == want, label
        ctx = %{calls: calls, checked_before: %{"summary" => "clear", "stale" => false}}
        assert AssemblyChecks.check("assembly_checked", true, ctx)["pass"] == pass, label
      end
    end

    test "the new scenarios start from files in priv/eval/files" do
      {:ok, scenarios} =
        Scenario.load_all(Path.join(Clay.Eval.root(), "priv/eval"), nil, Clay.Eval.root())

      for name <-
            ~w(feeder_tray_detent screwed_lid_box hinged_lid_pin magnet_lid birdhouse_regression) do
        s = Enum.find(scenarios, &(&1.name == name))
        assert s, "no scenario #{name}"
        assert s.expect["joints_cover_parts"] and s.expect["assembly_checked"]
        assert s.expect["assembly_errors"] == 0
        assert Enum.all?(Map.values(s.setup["files"]), &File.regular?/1)
      end
    end
  end

  describe "PluginChecks" do
    alias Clay.Eval.PluginChecks
    alias Clay.Plugins.Runs

    @run_id "20261004-120000-texture-ab12"

    # A project the texture plugin knurled: the lid made from lid_src by the
    # run, whose run.json records its input and output.
    setup %{tmp: tmp} do
      dir = Path.join(tmp, "knurled")
      project = %Clay.Project{slug: "knurled", dir: dir, title: "Knurled", main: "lid.scad"}
      run_dir = Path.join(dir, ".clay/plugins/runs/#{@run_id}")
      for sub <- ~w(in out), do: File.mkdir_p!(Path.join(run_dir, sub))
      File.write!(Path.join(run_dir, "in/lid.stl"), "solid in\nendsolid in\n")
      File.write!(Path.join(run_dir, "out/lid.stl"), "solid out\nendsolid out\n")

      Runs.write(project, %{
        "id" => @run_id,
        "plugin" => "texture",
        "version" => "1.0.0",
        "status" => "ok",
        "source" => "agent",
        "mode" => "derive",
        "object" => "lid",
        "args" => %{"plugin" => "texture", "params" => %{"pattern" => "knurl"}},
        "params" => %{"pattern" => "knurl", "depth" => 0.6},
        "inputs" => %{
          "object" => %{
            "id" => "lid",
            "file" => "in/lid.stl",
            "sha256" => Runs.sha256(Path.join(run_dir, "in/lid.stl"))
          }
        },
        "outputs" => [
          %{
            "name" => "mesh",
            "file" => "out/lid.stl",
            "sha256" => Runs.sha256(Path.join(run_dir, "out/lid.stl"))
          }
        ],
        "placed" => %{"mode" => "derive", "object" => "lid", "added" => []}
      })

      scene = %{
        "version" => 1,
        "objects" => [
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => ".clay/plugins/runs/#{@run_id}/out/lid.stl"},
            "derived" => %{
              "from" => "lid_src",
              "plugin" => "texture",
              "run" => @run_id,
              "output" => "mesh"
            }
          },
          %{
            "id" => "lid_src",
            "role" => "source",
            "source" => %{"type" => "scad", "file" => "lid.scad"},
            "parent" => "lid",
            "visible" => false
          }
        ]
      }

      File.write!(Path.join(dir, ".clay/scene.json"), Jason.encode!(scene))
      %{project: project, run_dir: run_dir}
    end

    defp plugin_check(project, key, value, calls \\ []),
      do: PluginChecks.check(key, value, PluginChecks.context(project, %{calls: calls}))

    test "plugin_ran: the plugin ran on the object with those params, and its output is in the scene",
         %{project: p} do
      assert %{"pass" => true} = plugin_check(p, "plugin_ran", ["texture"])

      assert %{"pass" => true} =
               plugin_check(p, "plugin_ran", [
                 %{"plugin" => "texture", "object" => "lid", "params" => %{"depth" => [0.5, 0.2]}}
               ])

      assert %{"pass" => false, "detail" => "split never ran"} =
               plugin_check(p, "plugin_ran", ["split"])

      assert %{"pass" => false, "detail" => "texture ran, but not with " <> _} =
               plugin_check(p, "plugin_ran", [
                 %{"plugin" => "texture", "params" => %{"pattern" => "hex"}}
               ])

      # Restored away: the run is on disk, but the lid is the plain scad again.
      Clay.Scene.replace_file(
        p,
        Jason.encode!(%{
          "version" => 1,
          "objects" => [
            %{
              "id" => "lid",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "lid.scad"}
            }
          ]
        })
      )

      assert %{"pass" => false, "detail" => detail} = plugin_check(p, "plugin_ran", ["texture"])
      assert detail =~ "nothing it made is in the scene"
    end

    test "provenance: what a plugin made traces to an intact run record", %{
      project: p,
      run_dir: run_dir
    } do
      assert %{"pass" => true} = plugin_check(p, "provenance", true)

      File.write!(Path.join(run_dir, "out/lid.stl"), "solid other\nendsolid other\n")

      assert %{"pass" => false, "detail" => "lid: lid.stl changed since " <> _} =
               plugin_check(p, "provenance", true)

      File.rm!(Path.join(run_dir, "run.json"))

      assert %{"pass" => false, "detail" => "lid: its run " <> _} =
               plugin_check(p, "provenance", true)
    end

    test "fits_printer: every part lies within the printer's usable volume some way up", %{
      project: p
    } do
      File.mkdir_p!(Path.join(p.dir, ".clay/out"))

      put = fn size ->
        File.write!(
          Path.join(p.dir, ".clay/out/scene.json"),
          Jason.encode!(%{
            "objects" => [%{"id" => "lid", "role" => "part", "bbox" => %{"size" => size}}]
          })
        )
      end

      # 170 mm stands on end in the A1 mini's 168 x 168 x 180 mm.
      put.([170, 40, 30])
      assert %{"pass" => true} = plugin_check(p, "fits_printer", "a1mini")
      put.([200, 40, 30])
      assert %{"pass" => false} = plugin_check(p, "fits_printer", "a1mini")
      assert %{"pass" => true} = plugin_check(p, "fits_printer", "x1c")
    end

    test "no_own_code: scripts and meshes the agent wrote or ran itself", %{project: p} do
      assert %{"pass" => true} =
               plugin_check(p, "no_own_code", true, [
                 %{"name" => "Edit", "input" => %{"file_path" => "/p/lid.scad"}},
                 %{"name" => "Bash", "input" => %{"command" => "ls .clay"}}
               ])

      for call <- [
            %{"name" => "Write", "input" => %{"file_path" => "/p/knurl.py"}},
            %{"name" => "edit", "input" => %{"paths" => ["/p/lid.stl"]}},
            %{"name" => "shell", "input" => %{"command" => ["zsh", "-lc", "python3 - <<'PY'"]}},
            %{
              "name" => "Bash",
              "input" => %{"command" => "uv run --project ../clay/plugins/texture x"}
            }
          ],
          do:
            assert(
              %{"pass" => false} = plugin_check(p, "no_own_code", true, [call]),
              inspect(call)
            )
    end

    test "the plugin scenarios load and start from real files" do
      {:ok, scenarios} = Scenario.load_all(Path.join(Eval.root(), "priv/eval"), nil, Eval.root())

      for name <-
            ~w(texture_lid_sides split_shelf_a1mini repair_broken_stl thread_knob_m8 gridfinity_drawer lithophane_photo) do
        s = Enum.find(scenarios, &(&1.name == name))
        assert s, "no scenario #{name}"
        assert s.expect["plugin_ran"] && s.expect["provenance"] && s.expect["undo_restores"]
        assert Enum.all?(Map.values(s.setup["files"]) ++ s.setup["attach"], &File.regular?/1)
      end
    end

    test "a scenario's plugin checks are checked when it loads", %{tmp: tmp} do
      path =
        scenario_file(tmp, "bad_plugins", %{
          "turns" => ["Texture it."],
          "expect" => %{
            "plugin_ran" => [%{"plugin" => "texture", "colour" => "red"}],
            "fits_printer" => "prusa",
            "provenance" => "yes"
          }
        })

      assert {:error, msg} = Scenario.load(path, tmp)
      assert msg =~ "unknown expect.plugin_ran keys: colour"
      assert msg =~ "expect.fits_printer must be a printer"
      assert msg =~ "expect.provenance must be true or false"
    end
  end

  test "Turn.run/5 gives design turns an hour, bounded by the run deadline and config", %{
    tmp: tmp
  } do
    previous =
      for key <- [:workspace, :claude, :agent_backends, :agent_turn_timeout],
          do: {key, Application.fetch_env(:clay, key)}

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(previous)
    end)

    workspace = Path.join(tmp, "workspace")
    File.mkdir_p!(workspace)
    Application.put_env(:clay, :workspace, workspace)
    cli = Path.join(tmp, "claude")

    File.write!(cli, """
    #!/bin/sh
    printf '%s\\n' '{"type":"result","is_error":false}'
    """)

    File.chmod!(cli, 0o755)
    Application.put_env(:clay, :claude, cli)
    Application.put_env(:clay, :agent_backends, ["claude", "codex"])
    {:ok, project} = Clay.Projects.create("eval turn deadline")
    supervisor = start_supervised!({Task.Supervisor, []})

    # A session traces only our callers and is destroyed even when an assertion fails.
    # Observing the actual launch avoids a timing seam or a ten-minute wait.
    Code.ensure_loaded!(Clay.Process)
    trace = :trace.session_create(:eval_turn_timeout, self(), [])

    try do
      assert :trace.function(trace, {Clay.Process, :open, 3}, true, []) == 1

      for {override, run_limit, expected_timeout} <- [
            {nil, to_timeout(hour: 2), to_timeout(hour: 1)},
            {nil, to_timeout(minute: 5), to_timeout(minute: 5)},
            {to_timeout(minute: 2), to_timeout(hour: 2), to_timeout(minute: 2)}
          ] do
        if override,
          do: Application.put_env(:clay, :agent_turn_timeout, override),
          else: Application.delete_env(:clay, :agent_turn_timeout)

        task =
          Task.Supervisor.async_nolink(supervisor, fn ->
            receive do
              {:run, deadline} ->
                Clay.Eval.Turn.run(project, "Make a vial case.", [], nil, deadline)
            end
          end)

        caller = task.pid
        assert :trace.process(trace, caller, true, [:call]) == 1
        started = System.monotonic_time(:millisecond)
        send(caller, {:run, started + run_limit})
        result = Task.await(task, to_timeout(second: 10))
        elapsed = System.monotonic_time(:millisecond) - started
        refute result.timed_out
        assert result.error == nil

        delivered = :trace.delivered(trace, :all)
        assert_receive {:trace_delivered, :all, ^delivered}
        assert_receive {:trace, ^caller, :call, {Clay.Process, :open, ["/bin/sh", _args, opts]}}
        assert Keyword.fetch!(opts, :timeout) in (expected_timeout - elapsed)..expected_timeout
      end
    after
      :trace.session_destroy(trace)
    end
  end

  @tag spec: "clay.agent_runtime.tools_required"
  test "an eval turn whose Clay tools didn't load stops with that error and no calls", %{
    tmp: tmp
  } do
    previous =
      for key <- [:workspace, :claude, :codex, :agent_backends],
          do: {key, Application.fetch_env(:clay, key)}

    on_exit(fn -> Clay.FakeAgentCLI.restore_env(previous) end)
    workspace = Path.join(tmp, "workspace")
    File.mkdir_p!(workspace)
    Application.put_env(:clay, :workspace, workspace)
    Application.put_env(:clay, :agent_backends, ["claude", "codex"])

    init = %{
      "type" => "system",
      "subtype" => "init",
      "session_id" => "toolless",
      "mcp_servers" => [%{"name" => "clay", "status" => "failed"}]
    }

    call = %{
      "type" => "assistant",
      "message" => %{
        "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "Bash", "input" => %{}}]
      }
    }

    codex_error =
      ~s(echo "Error: thread/start: thread/start failed: required MCP servers failed to ) <>
        ~s(initialize: clay" >&2; exit 1)

    for {backend, shell, events} <- [
          {"claude", ":",
           [init, call, Clay.FakeAgentCLI.said("No tools."), %{"type" => "result"}]},
          {"codex", codex_error, []}
        ] do
      Clay.FakeAgentCLI.fake_claude(tmp, shell, events)
      Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))
      {:ok, project} = Clay.Projects.create("eval tools #{backend}")
      project = Clay.Projects.update(project, agent_backend: backend)
      deadline = System.monotonic_time(:millisecond) + to_timeout(second: 10)
      result = Clay.Eval.Turn.run(project, "Go.", [], nil, deadline)
      assert result.error == Clay.Agent.Backend.tools_missing()
      assert {result.calls, result.replies, result.session} == {[], [], nil}
    end
  end

  describe "run/1 with a stand-in agent" do
    setup %{tmp: tmp} do
      workspace = Application.fetch_env!(:clay, :workspace)
      claude = Application.fetch_env!(:clay, :claude)
      codex = Application.fetch_env!(:clay, :codex)
      Application.put_env(:clay, :workspace, Path.join(tmp, "workspace"))
      File.mkdir_p!(Path.join(tmp, "workspace"))

      on_exit(fn ->
        Application.put_env(:clay, :workspace, workspace)
        Application.put_env(:clay, :claude, claude)
        Application.put_env(:clay, :codex, codex)
      end)

      agent = Path.join(tmp, "agent")
      File.mkdir_p!(agent)

      listener =
        start_supervised!(
          {Bandit, plug: Clay.EvalChatPlug, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
      fake_claude(tmp, agent, port)
      %{agent: agent}
    end

    # A stand-in for `claude -p`. Turn n records its arguments, copies files_<n>/
    # into the project, posts chat_<n> to the database fixture (what ask_user does on the
    # service), sleeps sleep_<n> seconds, then prints turn_<n>.jsonl.
    defp fake_claude(tmp, agent, port) do
      path = Path.join(tmp, "claude")

      File.write!(path, """
      #!/bin/sh
      d='#{agent}'
      n=$(( $(cat "$d/count" 2>/dev/null || echo 0) + 1 ))
      echo $n > "$d/count"
      printf '%s\\n' "$@" > "$d/args_$n"
      [ -d "$d/files_$n" ] && cp -R "$d/files_$n/." .
      [ -f "$d/chat_$n" ] && curl --silent --fail -X POST -H "x-project-dir: $PWD" --data-binary @"$d/chat_$n" http://127.0.0.1:#{port}/ > /dev/null
      [ -f "$d/sleep_$n" ] && sleep "$(cat "$d/sleep_$n")"
      cat "$d/turn_$n.jsonl"
      """)

      File.chmod!(path, 0o755)
      Application.put_env(:clay, :claude, path)
    end

    defp turn(agent, n, events, opts) do
      File.write!(
        Path.join(agent, "turn_#{n}.jsonl"),
        Enum.map_join(events, "\n", &Jason.encode!/1) <> "\n"
      )

      if question = opts[:asks] do
        entry = %{
          "id" => "q#{n}",
          "kind" => "question",
          "text" => question,
          "options" => opts[:options]
        }

        File.write!(Path.join(agent, "chat_#{n}"), Jason.encode!(entry) <> "\n")
      end

      for {rel, content} <- opts[:files] || [] do
        path = Path.join([agent, "files_#{n}", rel])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, content)
      end

      if opts[:sleep], do: File.write!(Path.join(agent, "sleep_#{n}"), "#{opts[:sleep]}")
    end

    defp session(id), do: %{"type" => "system", "subtype" => "init", "session_id" => id}

    defp said(text),
      do: %{
        "type" => "assistant",
        "message" => %{"content" => [%{"type" => "text", "text" => text}]}
      }

    defp called(id, tool, input),
      do: %{
        "type" => "assistant",
        "message" => %{
          "content" => [
            %{"type" => "tool_use", "id" => id, "name" => "mcp__clay__#{tool}", "input" => input}
          ]
        }
      }

    defp used(id, tool, input),
      do: %{
        "type" => "assistant",
        "message" => %{
          "content" => [%{"type" => "tool_use", "id" => id, "name" => tool, "input" => input}]
        }
      }

    defp answered(id, text),
      do: %{
        "type" => "user",
        "message" => %{
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => id,
              "content" => [%{"type" => "text", "text" => text}]
            }
          ]
        }
      }

    defp failed(id),
      do: %{
        "type" => "user",
        "message" => %{
          "content" => [%{"type" => "tool_result", "tool_use_id" => id, "is_error" => true}]
        }
      }

    @done %{"type" => "result", "is_error" => false}

    defp usage_result(cost) do
      Map.merge(@done, %{
        "usage" => %{
          "input_tokens" => 100,
          "cache_creation_input_tokens" => 200,
          "cache_read_input_tokens" => 300,
          "output_tokens" => 40
        },
        "total_cost_usd" => cost
      })
    end

    test "Claude model selection reaches initial and resumed turns and restores config", %{
      tmp: tmp,
      agent: agent
    } do
      original = Application.fetch_env(:clay, :claude_model)
      turn(agent, 1, [session("sonnet"), said("Ready."), @done], [])
      turn(agent, 2, [session("sonnet"), said("Ready."), @done], [])

      result =
        eval(tmp, %{"name" => "sonnet", "turns" => ["Go.", "Continue."], "expect" => %{}},
          mcp: &offline/3,
          model: "claude-sonnet-5-5"
        )

      for n <- 1..2 do
        assert File.read!(Path.join(agent, "args_#{n}")) =~ "--model\nclaude-sonnet-5-5"
      end

      assert File.read!(Path.join(agent, "args_2")) =~ "--resume\nsonnet"
      report = Jason.decode!(File.read!(Path.join(result.dir, "report.json")))
      assert report["claude_model"] == "claude-sonnet-5-5"
      assert Application.fetch_env(:clay, :claude_model) == original
      assert Application.get_env(:clay, :codex_config) == %{}
    end

    test "Claude cumulative costs become turn costs in metadata and both eval reports", %{
      tmp: tmp,
      agent: agent
    } do
      turn(agent, 1, [session("usage"), said("Ready."), usage_result(0.01)], [])

      turn(
        agent,
        2,
        [session("usage"), said("Ready."), usage_result(0.02), usage_result(0.02)],
        []
      )

      result =
        eval(tmp, %{"name" => "usage", "turns" => ["Go.", "Continue."], "expect" => %{}},
          mcp: &offline/3,
          keep: true
        )

      assert [run] = result.runs

      assert run["usage"] == %{
               "ordinary_input" => 200,
               "cache_write" => 400,
               "cache_read" => 600,
               "output" => 80
             }

      assert_in_delta run["estimated_cost_usd"], 0.02, 1.0e-10
      assert [first, second] = run["turn_usage"]
      assert first["estimated_cost_usd"] == 0.01
      assert second["estimated_cost_usd"] == 0.01
      assert first["cumulative_cost_usd"] == 0.01
      assert second["cumulative_cost_usd"] == 0.02
      assert first["session"] == second["session"]
      assert Clay.Projects.get!(run["slug"]).agent_usage == run["turn_usage"]

      json = result.dir |> Path.join("report.json") |> File.read!() |> Jason.decode!()
      assert json["runs"] == [run]
      md = File.read!(Path.join(result.dir, "report.md"))
      assert md =~ "estimated API cost"
      assert md =~ "$0.020000"
      assert md =~ "200 input, 400 cache write, 600 cache read, 80 output"
      assert md =~ "| 1 | 100 | 200 | 300 | 40 | $0.010000 | Claude Code reported estimate |"
      assert md =~ "| 2 | 100 | 200 | 300 | 40 | $0.010000 | Claude Code reported estimate |"
    end

    test "Codex evals price ordinary input separately from cache writes and reads", %{
      tmp: tmp,
      agent: agent
    } do
      Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))

      for n <- 1..2 do
        turn(
          agent,
          n,
          [
            %{"type" => "thread.started", "thread_id" => "cx-usage"},
            %{
              "type" => "turn.completed",
              "usage" => %{
                "input_tokens" => 9000 * n,
                "cache_write_input_tokens" => 2000 * n,
                "cached_input_tokens" => 3000 * n,
                "output_tokens" => 500 * n
              }
            }
          ],
          []
        )
      end

      result =
        eval(tmp, %{"name" => "cx_usage", "turns" => ["Go.", "Continue."], "expect" => %{}},
          backend: "codex",
          model: "gpt-6.1-sol",
          mcp: &offline/3
        )

      assert [run] = result.runs
      assert run["kept"] == nil

      assert run["usage"] == %{
               "ordinary_input" => 8000,
               "cache_write" => 4000,
               "cache_read" => 6000,
               "output" => 1000
             }

      assert length(run["turn_usage"]) == 2
      assert_in_delta run["estimated_cost_usd"], 0.0366, 1.0e-10
      json = result.dir |> Path.join("report.json") |> File.read!() |> Jason.decode!()
      assert json["runs"] == [run]
      md = File.read!(Path.join(result.dir, "report.md"))
      assert md =~ "$0.036600"
      assert md =~ "| 2 | 4000 | 2000 | 3000 | 500 | $0.018300 |"
    end

    test "a failed Codex eval turn invalidates the baseline before a resume", %{
      agent: agent
    } do
      Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))
      {:ok, project} = Clay.Projects.create("eval_resume")

      project =
        Clay.Projects.update(project,
          agent_backend: "codex",
          agent_settings: %{"codex" => %{"model" => "gpt-6.1-sol"}}
        )

      deadline = System.monotonic_time(:millisecond) + to_timeout(second: 10)

      results =
        for {input, output, n} <- [{100, 10, 1}, {nil, nil, 2}, {400, 40, 3}, {500, 50, 4}] do
          terminal =
            if input do
              %{
                "type" => "turn.completed",
                "usage" => %{"input_tokens" => input, "output_tokens" => output}
              }
            else
              %{"type" => "turn.failed", "error" => %{"message" => "connection lost"}}
            end

          turn(
            agent,
            n,
            [%{"type" => "thread.started", "thread_id" => "cx-resume"}, terminal],
            []
          )

          Clay.Eval.Turn.run(project, "Go.", [], if(n > 1, do: "cx-resume"), deadline)
        end

      assert [first, failed, resumed, following] = results
      assert first.usage["ordinary_input"] == 100
      assert failed.error == "Agent error: connection lost"
      assert failed.usage["unavailable_reason"] == "missing_usage"
      assert failed.usage["estimated_cost_usd"] == nil
      assert resumed.usage["ordinary_input"] == nil
      assert resumed.usage["estimated_cost_usd"] == nil
      assert resumed.usage["unavailable_reason"] == "missing_baseline"
      assert resumed.usage["cumulative_usage"]["ordinary_input"] == 400
      assert following.usage["ordinary_input"] == 100
      assert following.usage["output"] == 10
      assert_in_delta following.usage["estimated_cost_usd"], 0.0003, 1.0e-12
      assert Clay.Projects.get!(project.slug).agent_usage == Enum.map(results, & &1.usage)
    end

    test "malformed Codex counts leave eval reports usable with an unknown cost", %{
      tmp: tmp,
      agent: agent
    } do
      Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))

      turn(
        agent,
        1,
        [
          %{"type" => "thread.started", "thread_id" => "cx-invalid"},
          %{
            "type" => "turn.completed",
            "usage" => %{
              "input_tokens" => Integer.pow(10, 400),
              "output_tokens" => 1
            }
          }
        ],
        []
      )

      result =
        eval(tmp, %{"name" => "cx_invalid", "turns" => ["Go."], "expect" => %{}},
          backend: "codex",
          mcp: &offline/3,
          keep: true
        )

      assert [%{"error" => nil, "estimated_cost_usd" => nil} = run] = result.runs
      assert [%{"unavailable_reason" => "invalid_usage"} = invalid] = run["turn_usage"]
      assert invalid["ordinary_input"] == nil
      assert invalid["estimated_cost_usd"] == nil
      assert Clay.Projects.get!(run["slug"]).agent_usage == [invalid]
      json = result.dir |> Path.join("report.json") |> File.read!() |> Jason.decode!()
      assert json["runs"] == [run]
      assert File.read!(Path.join(result.dir, "report.md")) =~ "unavailable"
    end

    # Clay's own tools, called in this BEAM instead of over HTTP.
    defp in_process(project, tool, args),
      do:
        tool
        |> Clay.MCP.Tools.call(args, project.slug)
        |> Jason.encode!()
        |> Jason.decode!()
        |> MCP.result()

    defp offline(_project, _tool, _args), do: {:error, "offline"}

    defp eval(tmp, map, opts) do
      scenario_file(Path.join(tmp, "scenarios"), map["name"], map)

      capture_io(fn ->
        send(
          self(),
          {:result,
           Eval.run(
             [scenarios: Path.join(tmp, "scenarios"), results: Path.join(tmp, "results")] ++ opts
           )}
        )
      end)

      assert_received {:result, {:ok, result}}
      result
    end

    for backend <- ["claude", "codex"] do
      @tag spec: ["clay.drafting_sheets.new_designs_only", "clay.drafting_notes.useful_volume"]
      @tag backend: backend
      test "#{backend} result image blocks reach sheet ordering without retaining image data",
           %{agent: agent, backend: backend} do
        if backend == "codex",
          do: Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))

        # Native image blocks from bounce1; only data is replaced with the existing 1 px PNG.
        image =
          Jason.decode!(
            "{\"claude\":{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8X8AAAAASUVORK5CYII=\"}},\"codex\":{\"type\":\"image\",\"data\":\"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8X8AAAAASUVORK5CYII=\",\"mimeType\":\"image/png\"}}"
          )[backend]

        data = image["data"] || image["source"]["data"]

        events =
          Enum.flat_map(
            [
              {"plain", "look", false, []},
              {"picture", "look", false, [image]},
              {"sheet", "draw_sheet", false, [image]},
              {"model", "new_part", false, []}
            ],
            fn {id, tool, error, pictures} ->
              result = %{isError: error, content: [%{type: "text", text: "Result."} | pictures]}

              Clay.FakeAgentCLI.comment_open(backend, id, tool, %{}) ++
                [Clay.FakeAgentCLI.comment_result(backend, id, result)]
            end
          )

        turn(agent, 1, events ++ [Clay.FakeAgentCLI.done(backend)], [])
        {:ok, project} = Clay.Projects.create("eval_image_#{backend}")
        project = Clay.Projects.update(project, agent_backend: backend)
        deadline = System.monotonic_time(:millisecond) + to_timeout(second: 10)
        result = Clay.Eval.Turn.run(project, "Go.", [], nil, deadline)
        assert result.error == nil
        assert [_, _, _, _] = result.calls

        assert Enum.map(result.calls, & &1["has_image"]) == [false, true, true, false]
        assert Enum.map(result.calls, & &1["result"]) == List.duplicate("Result.", 4)
        refute Jason.encode!(result.calls) =~ data
      end

      @tag spec: "clay.drafting_sheets.new_designs_only"
      @tag backend: backend
      test "#{backend} frames captured from a real turn reach the eval's call list",
           %{tmp: tmp, agent: agent, backend: backend} do
        if backend == "codex",
          do: Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))

        native =
          "../fixtures/agent/#{backend}.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()
          |> Enum.map(& &1["native"])

        events =
          case backend do
            "claude" ->
              [session("native")] ++ native ++ [said("Done."), @done]

            "codex" ->
              [%{"type" => "thread.started", "thread_id" => "native"}] ++
                native ++
                [
                  %{
                    "type" => "item.completed",
                    "item" => %{"id" => "r", "type" => "agent_message", "text" => "Done."}
                  },
                  %{"type" => "turn.completed", "usage" => %{}}
                ]
          end

        turn(agent, 1, events, [])

        result =
          eval(tmp, %{"name" => "native_#{backend}", "turns" => ["Go."], "expect" => %{}},
            backend: backend,
            mcp: &offline/3,
            keep: true
          )

        assert [run] = result.runs
        assert run["tool_calls"] == %{"post_note" => 1, "get_reference" => 1}
        assert run["tool_errors"] == %{"get_reference" => 1}
      end
    end

    for backend <- ["claude", "codex"] do
      @tag spec: "clay.drafting_sheets.new_designs_only"
      @tag backend: backend
      test "sheet checks read #{backend} file writes and message groups",
           %{tmp: tmp, agent: agent, backend: backend} do
        if backend == "codex",
          do: Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))

        sheet = %{
          "id" => "sheet",
          "type" => "mcp_tool_call",
          "server" => "clay",
          "tool" => "draw_sheet",
          "arguments" => %{}
        }

        sheet_events =
          case backend do
            "claude" ->
              [called("sheet", "draw_sheet", %{}), answered("sheet", "Sheet drawn.")]

            "codex" ->
              [
                %{"type" => "item.started", "item" => Map.put(sheet, "status", "in_progress")},
                %{
                  "type" => "item.completed",
                  "item" =>
                    Map.merge(sheet, %{
                      "status" => "completed",
                      "result" => %{"content" => [%{"type" => "text", "text" => "Sheet drawn."}]}
                    })
                }
              ]
          end

        write_events =
          case backend do
            "claude" ->
              [
                used("write", "Write", %{"file_path" => "base.scad", "content" => "cube(10);"}),
                answered("write", "File written.")
              ]

            "codex" ->
              [
                %{
                  "type" => "item.completed",
                  "item" => %{
                    "id" => "write",
                    "type" => "file_change",
                    "status" => "completed",
                    "changes" => [%{"path" => "base.scad", "kind" => "add"}]
                  }
                }
              ]
          end

        for n <- 1..4 do
          calls =
            case n do
              1 -> sheet_events
              2 -> write_events
              _ -> []
            end

          input = %{"kind" => "decision", "text" => "Opens flat"}

          note_events =
            case backend do
              "claude" ->
                [
                  called("note-#{n}", "post_note", input),
                  answered("note-#{n}", "Posted.")
                ]

              "codex" ->
                tool = %{
                  "id" => "note-#{n}",
                  "type" => "mcp_tool_call",
                  "server" => "clay",
                  "tool" => "post_note",
                  "arguments" => Jason.encode!(input)
                }

                [
                  %{"type" => "item.started", "item" => Map.put(tool, "status", "in_progress")},
                  %{
                    "type" => "item.completed",
                    "item" =>
                      Map.merge(tool, %{
                        "result" => %{"content" => [%{"type" => "text", "text" => "Posted."}]},
                        "status" => "completed"
                      })
                  }
                ]
            end

          events =
            case backend do
              "claude" ->
                [session("notes-session")] ++
                  calls ++ note_events ++ [said("The case is ready."), @done]

              "codex" ->
                [%{"type" => "thread.started", "thread_id" => "notes-session"}] ++
                  calls ++
                  note_events ++
                  [
                    %{
                      "type" => "item.completed",
                      "item" => %{
                        "id" => "reply",
                        "type" => "agent_message",
                        "text" => "The case is ready."
                      }
                    },
                    %{"type" => "turn.completed", "usage" => %{}}
                  ]
            end

          opts = if n in [1, 3], do: [asks: "Which layout?", options: ["Flat", "Tall"]], else: []

          opts =
            if calls == write_events,
              do: Keyword.put(opts, :files, [{"base.scad", "cube(10);"}]),
              else: opts

          turn(agent, n, events, opts)
        end

        result =
          eval(
            tmp,
            %{
              "name" => "sheets_#{backend}",
              "turns" => ["Design the case", "Change the wall"],
              "answers" => [%{"when" => "*", "reply" => "first"}],
              "expect" => %{
                "sheet_before_model" => true,
                "sheets_on_tweaks_max" => 0,
                "notes_posted" => %{"min" => 2, "max" => 12},
                "notes_on_tweaks_max" => 1
              }
            },
            backend: backend,
            mcp: &offline/3,
            keep: true
          )

        assert [run] = result.runs
        assert run["backend"] == backend
        assert run["session"] == "notes-session"
        assert run["turns"] == 4

        assert run["tool_calls"] == %{
                 "post_note" => 4,
                 "draw_sheet" => 1,
                 if(backend == "claude", do: "Write", else: "edit") => 1
               }

        assert [%{"answer" => "Flat"}, %{"answer" => "Flat"}] = run["questions"]
        checks = Map.new(run["checks"], &{&1["check"], &1})
        assert checks["notes_posted"]["pass"]

        assert checks["notes_posted"]["detail"] ==
                 "2 notes on the first scripted message (2 to 12)"

        refute checks["notes_on_tweaks_max"]["pass"]

        assert checks["notes_on_tweaks_max"]["detail"] ==
                 "most notes on a later scripted message: 2"

        assert checks["progress_notes_max"]["pass"]
        assert checks["reply_words_max"]["pass"]
        assert checks["reply_sentences_max"]["pass"]
        project = Clay.Projects.get!(run["slug"])

        refute Enum.any?(
                 Clay.Chat.history(project),
                 &(&1["kind"] == "tool" and &1["name"] == "post_note")
               )

        assert [run] = result.runs
        assert run["error"] == nil
        assert run["turns"] == 4
        assert [%{"answer" => "Flat"}, %{"answer" => "Flat"}] = run["questions"]
        assert run["tool_calls"]["draw_sheet"] == 1
        assert run["tool_calls"][if(backend == "claude", do: "Write", else: "edit")] == 1

        assert File.read!(Path.join(Clay.Projects.get!(run["slug"]).dir, "base.scad")) ==
                 "cube(10);"

        checks = Map.new(run["checks"], &{&1["check"], &1})
        assert checks["sheet_before_model"]["pass"]
        assert checks["sheets_on_tweaks_max"]["pass"]

        assert checks["sheets_on_tweaks_max"]["detail"] ==
                 "most sheets on a later scripted message: 0"
      end
    end

    @holder """
    include <.clay/clay.scad>
    difference() {
      translate([-100, -12.5, 0]) cube([200, 25, 10]);
      clay_negative("pencil");
    }
    """

    @scene %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "shelf",
          "name" => "Shelf",
          "role" => "context",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => [220, 40, 5]}
        },
        %{
          "id" => "holder",
          "name" => "Holder",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "holder.scad"},
          "parent" => "shelf",
          "transform" => %{"translate" => [0, 0, 5]}
        },
        %{
          "id" => "pencil",
          "name" => "Pencil",
          "role" => "fixture",
          "source" => %{"type" => "library", "name" => "pencil"},
          "parent" => "holder",
          "transform" => %{"translate" => [0, 0, 6]}
        }
      ]
    }

    @tag :openscad
    @tag timeout: to_timeout(minute: 10)
    test "answers the question by rule, resumes the session, scores with Clay's tools, keeps a failed run",
         %{tmp: tmp, agent: agent} do
      turn(
        agent,
        1,
        [
          session("fake-1"),
          called("c1", "ask_user", %{}),
          said("Which depth do you want?"),
          @done
        ],
        asks: "How deep should the channel be?",
        options: [%{"label" => "Shallow", "image" => "a.png"}, "Deep"]
      )

      # A turn that breaks every conversation rule: two progress notes, a tool
      # error, a look at a cut from its kept side, a search of the whole disk,
      # and a last reply of four sentences that asks in prose.
      section = %{"axis" => "x", "offset" => 0, "keep" => "above"}

      turn(
        agent,
        2,
        [
          session("fake-1"),
          said("Carving the channel now."),
          called("c2", "look", %{}),
          failed("c2"),
          called("c3", "printability", %{"rotate" => [180, 0, 0]}),
          said("Checking the section next."),
          called("c4", "look", %{"views" => ["right"], "section" => section}),
          answered(
            "c4",
            "View: right; section at x = 0, keeping the larger x side\nSaved: a.png"
          ),
          used("c5", "Bash", %{"command" => "find / -name holder.scad 2>/dev/null | head -1"}),
          said(
            "Holder done with a pencil channel on top. It sits on the shelf. The pencil lies in it. Want it longer?"
          ),
          @done
        ],
        files: [{"holder.scad", @holder}, {".clay/scene.json", Jason.encode!(@scene)}]
      )

      File.write!(Path.join(tmp, "photo.png"), "png")

      result =
        eval(
          tmp,
          %{
            "name" => "channel",
            "turns" => ["Make a pencil holder on the shelf."],
            "answers" => [%{"when" => "deep", "reply" => "option:2"}],
            "setup" => %{
              "scene" => %{"objects" => [Enum.at(@scene["objects"], 0)]},
              "media" => [Path.join(tmp, "photo.png")]
            },
            "expect" => %{
              "parts" => %{"min" => 2},
              "fixtures_include" => ["pencil"],
              "fixture_params" => %{"pencil" => %{"thickness" => [7, 0.1], "length" => [200, 1]}},
              "fit" => "ok",
              "held" => %{"max_proud_mm" => 0},
              "supported" => true,
              "watertight" => true,
              "thin_walls" => true,
              "printable" => %{"max_islands" => 0},
              "uses_negative" => true,
              "hung_on" => "shelf",
              "tools_used" => ["look", "check_fit"],
              "max_minutes" => 10
            }
          },
          mcp: &in_process/3
        )

      assert [run] = result.runs
      refute result.passed?
      assert %{"turns" => 2, "stopped" => "nothing left to say", "error" => nil} = run

      checks = Map.new(run["checks"], &{&1["check"], &1})

      for passing <-
            ~w(fixtures_include fit supported watertight thin_walls printable uses_negative hung_on reply_words_max max_minutes),
          do: assert(checks[passing]["pass"], "#{passing}: #{checks[passing]["detail"]}")

      assert %{"pass" => false, "detail" => "1 printed part (holder)"} = checks["parts"]
      assert %{"pass" => false, "detail" => "never called check_fit"} = checks["tools_used"]
      assert checks["fit"]["detail"] == "3 pairs, all ok"
      assert checks["hung_on"]["detail"] == "holder on shelf"
      assert checks["uses_negative"]["detail"] == "holder carves pencil"
      assert checks["supported"]["detail"] == "pencil 0.4 mm from holder"
      assert checks["thin_walls"]["detail"] == "holder: no wall under 1.2 mm"
      # The agent's own orientation was tried only if as modelled failed.
      assert checks["printable"]["detail"] =~ "holder: as modelled, 0 islands"

      # The deliberately bad parts of the solution each fail their check.
      assert %{"pass" => false, "detail" => "pencil length = 178, not 200 ± 1"} =
               checks["fixture_params"]

      assert %{"pass" => false, "detail" => held} = checks["held"]
      assert held =~ ~r/^pencil: \d+% inside holder, but 3 mm above its top$/

      assert %{"pass" => false, "detail" => "most sentences in a reply: 4, " <> _} =
               checks["reply_sentences_max"]

      assert %{"pass" => false, "detail" => prose} = checks["prose_questions_max"]
      assert prose == ~s|1 turn ended on a question outside ask_user: "Want it longer?"|

      assert %{"pass" => false, "detail" => "2 progress notes: " <> _} =
               checks["progress_notes_max"]

      assert %{"pass" => false, "detail" => "1 tool error: look " <> _} =
               checks["tool_errors_max"]

      assert %{"pass" => false, "detail" => "1 path outside the project: Bash /"} =
               checks["outside_project_max"]

      assert %{"pass" => false, "detail" => hidden} = checks["hidden_cuts_max"]
      assert hidden =~ "the right view of a section keeping x >= 0"

      assert [
               %{
                 "text" => "How deep should the channel be?",
                 "pictures" => true,
                 "answer" => "Deep"
               } = q
             ] = run["questions"]

      assert q["rule"] == ~s|when "deep": option:2|

      assert run["tool_calls"] == %{
               "ask_user" => 1,
               "look" => 2,
               "printability" => 1,
               "Bash" => 1
             }

      assert run["tool_errors"] == %{"look" => 1}

      # The second turn resumed the first's session and carried the tapped answer.
      args = File.read!(Path.join(agent, "args_2"))
      assert args =~ "--resume\nfake-1"
      assert args =~ "Deep"

      # A failed run keeps its project, which reads like a normal conversation.
      project = Clay.Projects.get!(run["slug"])
      assert run["kept"] == project.dir
      assert project.agent_sessions == %{"claude" => "fake-1"}
      assert [_] = Path.wildcard(Path.join(project.dir, ".clay/media/*_photo.png"))

      kinds =
        project
        |> Clay.Chat.history()
        |> Enum.map(& &1["kind"])
        |> Enum.reject(&(&1 == "pad_item"))

      assert Enum.frequencies(kinds) == %{
               "user" => 2,
               "question" => 1,
               "tool" => 5,
               "assistant" => 4
             }

      assert Enum.take(kinds, 1) == ["user"]

      assert %{"text" => "Deep"} =
               project
               |> Clay.Chat.history()
               |> Enum.filter(&(&1["kind"] == "user"))
               |> List.last()

      md = File.read!(Path.join(result.dir, "report.md"))

      assert md =~
               "| channel | 1 | **FAIL** | parts, fixture_params, held, tools_used, reply_sentences_max, prose_questions_max, progress_notes_max, tool_errors_max, outside_project_max, hidden_cuts_max | 2 |"

      assert %{"runs" => [%{"scenario" => "channel"}], "failed" => 1} =
               Jason.decode!(File.read!(Path.join(result.dir, "report.json")))

      assert File.regular?(Path.join(result.dir, "sheet.png"))
      assert File.regular?(Path.join(result.dir, run["look"]))
    end

    @tag :openscad
    @tag timeout: to_timeout(minute: 10)
    test "trace_truth measures the traced pockets against the photo's own tools" do
      {:ok, project} = Clay.Projects.create("traced")
      points = [[-15, -5], [15, -5], [15, 5], [-15, 5]]

      outlines = %{"objects" => [%{"id" => "t1", "points" => points, "centroid" => [100, 50]}]}
      File.mkdir_p!(Clay.Project.path(project, "traces/1"))
      File.write!(Clay.Project.path(project, "traces/1/outlines.json"), Jason.encode!(outlines))

      block = %{
        "id" => "block",
        "role" => "fixture",
        "source" => %{"type" => "outline", "points" => points, "thickness" => 6},
        "transform" => %{"translate" => [100, 50, 0]},
        "clearance" => 0.5
      }

      :ok =
        Clay.Scene.replace_file(project, Jason.encode!(%{"version" => 1, "objects" => [block]}))

      rect = fn x0, x1 -> [[[x0, 45], [x1, 45], [x1, 55], [x0, 55], [x0, 45]]] end

      expect = %{
        "trace_truth" => %{"max_play_mm" => 1},
        "fixture_params" => %{"t1" => %{"thickness" => [6, 0]}}
      }

      score = fn tools ->
        Score.run(
          project,
          expect,
          %{calls: [], replies: [], minutes: 0, truth: tools},
          &in_process/3
        )
      end

      assert %{checks: [params, truth]} =
               score.([%{"name" => "block", "polygon" => rect.(85, 115), "thickness" => 6}])

      assert %{"check" => "fixture_params", "pass" => true, "detail" => "block: thickness 6 ± 0"} =
               params

      assert %{"check" => "trace_truth", "pass" => true, "detail" => "block (block): fits, " <> _} =
               truth

      too_big = %{"name" => "block", "polygon" => rect.(83, 117), "thickness" => 8}
      assert %{checks: [_, %{"pass" => false, "detail" => detail}]} = score.([too_big])
      assert detail =~ ~r/^block \(block\): sticks out of its pocket by 1\.\d+ mm$/

      assert %{checks: [_, %{"pass" => false, "detail" => thin}]} =
               score.([%{"name" => "block", "polygon" => rect.(85, 115), "thickness" => 10}])

      assert thin == "block (block): 6 mm deep for a 10 mm tool"
    end

    test "stops at max_turns with the question still open", %{tmp: tmp, agent: agent} do
      for n <- 1..2,
          do:
            turn(agent, n, [session("s#{n}"), said("Which one?"), @done],
              asks: "Size #{n}?",
              options: ["S", "M"]
            )

      result =
        eval(tmp, %{"name" => "asks", "turns" => ["Go."], "max_turns" => 2, "expect" => %{}},
          mcp: &offline/3,
          keep: false
        )

      assert [
               %{
                 "stopped" => "max_turns (2) with a question open",
                 "turns" => 2,
                 "passed" => true
               } = run
             ] = result.runs

      assert [%{"answer" => "S"}, %{"answer" => nil}] = run["questions"]
      # Nothing failed and keep is off, so the project is gone.
      assert run["kept"] == nil
      refute File.exists?(Path.join([tmp, "workspace", run["slug"]]))
    end

    test "reads Codex's stream: a failed shell call, an edit outside, what a look answered",
         %{tmp: tmp, agent: agent} do
      # The same stand-in, run as `codex exec --json`.
      Application.put_env(:clay, :codex, Application.fetch_env!(:clay, :claude))

      look = %{
        "views" => ["front"],
        "section" => %{"axis" => "y", "offset" => 0, "keep" => "below", "in" => "bin"}
      }

      said = fn id, text ->
        %{
          "type" => "item.completed",
          "item" => %{"id" => id, "type" => "agent_message", "text" => text}
        }
      end

      shell = %{
        "id" => "i1",
        "type" => "command_execution",
        "command" => "/bin/zsh -lc 'cat CLAUDE.md'"
      }

      tool = %{
        "id" => "i2",
        "type" => "mcp_tool_call",
        "server" => "clay",
        "tool" => "look",
        "arguments" => look
      }

      answer =
        "View: front; section at y = 0 in bin's frame (world y = 0, keeping world y <= 0), keeping the smaller y side"

      turn(
        agent,
        1,
        [
          %{"type" => "thread.started", "thread_id" => "cx-1"},
          said.("i0", "I'll look for the instructions first."),
          %{"type" => "item.started", "item" => Map.put(shell, "status", "in_progress")},
          %{
            "type" => "item.completed",
            "item" =>
              Map.merge(shell, %{
                "aggregated_output" => "cat: CLAUDE.md: No such file or directory\n",
                "exit_code" => 1,
                "status" => "failed"
              })
          },
          %{"type" => "item.started", "item" => Map.put(tool, "status", "in_progress")},
          %{
            "type" => "item.completed",
            "item" =>
              Map.merge(tool, %{
                "result" => %{"content" => [%{"type" => "text", "text" => answer}]},
                "status" => "completed"
              })
          },
          %{
            "type" => "item.completed",
            "item" => %{
              "id" => "i3",
              "type" => "file_change",
              "changes" => [%{"path" => "/elsewhere/bin.scad", "kind" => "update"}]
            }
          },
          said.("i4", "Made the bin."),
          %{"type" => "turn.completed", "usage" => %{}}
        ],
        []
      )

      result =
        eval(tmp, %{"name" => "codexy", "turns" => ["Go."], "expect" => %{}},
          mcp: &offline/3,
          backend: "codex",
          model: "z-ai/glm-5.3-flash",
          reasoning_effort: "medium",
          provider: "openrouter"
        )

      assert [run] = result.runs
      assert run["session"] == "cx-1"
      assert is_number(run["wall_seconds"])
      args = File.read!(Path.join(agent, "args_1"))
      assert args =~ ~s(model="z-ai/glm-5.3-flash")
      assert args =~ ~s(model_reasoning_effort="medium")
      assert args =~ ~s(model_provider="openrouter")
      assert args =~ ~s(model_providers.openrouter.wire_api="responses")
      assert args =~ ~s(model_providers.openrouter.env_key="OPENROUTER_API_KEY")
      assert args =~ ~s(model_providers.openrouter.base_url="https://openrouter.ai/api/v1")
      assert Application.get_env(:clay, :codex_config) == %{}
      assert run["tool_calls"] == %{"shell" => 1, "look" => 1, "edit" => 1}
      checks = Map.new(run["checks"], &{&1["check"], &1})

      assert %{"pass" => false, "detail" => errors} = checks["tool_errors_max"]

      assert errors ==
               ~s|1 tool error: shell "/bin/zsh -lc 'cat CLAUDE.md'" → "cat: CLAUDE.md: No such file or directory"|

      assert %{
               "pass" => false,
               "detail" => "1 path outside the project: edit /elsewhere/bin.scad"
             } =
               checks["outside_project_max"]

      assert %{"pass" => false, "detail" => hidden} = checks["hidden_cuts_max"]
      assert hidden =~ "the front view of a section keeping y <= 0"

      assert %{"pass" => true, "detail" => "1 progress note: " <> _} =
               checks["progress_notes_max"]
    end

    test "a blank setup scene isn't rendered, so it leaves no note", %{tmp: tmp, agent: agent} do
      turn(agent, 1, [session("blank"), said("Done."), @done], [])

      result =
        eval(
          tmp,
          %{
            "name" => "blank",
            "turns" => ["Go."],
            "setup" => %{"scene" => %{"objects" => []}},
            "expect" => %{}
          },
          mcp: &offline/3
        )

      assert [%{"notes" => [], "passed" => true}] = result.runs
    end

    @tag :openscad
    @tag timeout: to_timeout(minute: 5)
    @tag spec: ["clay.print_flow.asked_export", "clay.print_flow.advice"]
    test "eval leaves draft work pending and checks Main without another prompt",
         %{tmp: tmp, agent: agent} do
      draft = %{
        "id" => "a",
        "name" => "Lid",
        "at" => "2020-01-01T00:00:00Z"
      }

      meta_file = Path.join(tmp, "old-draft.json")
      scene_file = Path.join(tmp, "old-draft-scene.json")
      File.write!(meta_file, Jason.encode!(draft))
      File.write!(scene_file, Jason.encode!(%{"version" => 1, "objects" => []}))

      draft_scene = %{
        "version" => 1,
        "objects" => [
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 40, 3]}
          }
        ]
      }

      turn(agent, 1, [session("guard"), said("Drafted the lid."), usage_result(0.02)],
        files: [
          {".clay/drafts/a/.clay/scene.json", Jason.encode!(draft_scene)}
        ]
      )

      turn(agent, 2, [session("guard"), said("Copied the lid."), usage_result(0.03)],
        files: [
          {".clay/drafts/a/.clay/scene.json", Jason.encode!(%{"version" => 1, "objects" => []})}
        ]
      )

      turn(agent, 3, [session("guard"), said("Asked about the lid."), usage_result(0.04)], [])

      box = fn id, size, z ->
        %{
          "id" => id,
          "name" => String.capitalize(id),
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => size},
          "transform" => %{"translate" => [0, 0, z]}
        }
      end

      result =
        eval(
          tmp,
          %{
            "name" => "guarded",
            "turns" => ["Add a lid."],
            "setup" => %{
              "files" => %{
                ".clay/drafts/a/.clay/draft.json" => meta_file,
                ".clay/drafts/a/.clay/scene.json" => scene_file
              },
              "scene" => %{
                "objects" => [box.("box", [40, 40, 20], 0), box.("lid", [40, 40, 3], 20)]
              }
            },
            "expect" => %{
              "assembly_checked" => true,
              "no_unasked_turns" => true,
              "main_untouched_until_copy" => true
            }
          },
          mcp: &in_process/3
        )

      assert [%{"turns" => 1, "guard" => []} = run] = result.runs
      assert_in_delta run["estimated_cost_usd"], 0.02, 1.0e-10
      assert run["usage"]["output"] == 40
      assert length(run["turn_usage"]) == 1
      assert Clay.Projects.get!(run["slug"]).agent_usage == run["turn_usage"]
      refute File.exists?(Path.join(agent, "args_2"))
      project = Clay.Projects.get!(run["slug"])
      assert [%{kind: "assembly check", status: :done}] = Clay.Jobs.list(project.id)
      assert [%{"objects" => ["lid"]}] = Clay.Workpad.Drafts.uncopied(project, nil)
      assert Clay.Mechanics.report(project)["issues"] != []

      # The guard's check isn't the agent's.
      assert [%{"check" => "assembly_checked", "pass" => false, "detail" => detail}] =
               Enum.filter(run["checks"], &(&1["check"] == "assembly_checked"))

      assert detail =~ "never called check_assembly"

      for key <- ~w(no_unasked_turns main_untouched_until_copy) do
        assert Enum.find(run["checks"], &(&1["check"] == key))["pass"]
      end

      notes =
        for %{"kind" => "note"} = n <- Clay.Chat.history(Clay.Projects.get!(run["slug"])), do: n

      assert notes == []
    end

    @tag spec: "clay.drafting_notes.useful_volume"
    @tag :openscad
    @tag timeout: to_timeout(minute: 5)
    test "advice starts no extra turn and notes count toward the requested message",
         %{tmp: tmp, agent: agent} do
      note = fn n ->
        [
          called("note-#{n}", "post_note", %{"kind" => "problem", "text" => "The lid floats"}),
          answered("note-#{n}", "Posted.")
        ]
      end

      turn(agent, 1, [session("guard-notes")] ++ note.(1) ++ [said("Put the lid on."), @done], [])

      turn(agent, 2, [session("guard-notes"), said("Changed the wall."), @done], [])

      box = fn id, size, z ->
        %{
          "id" => id,
          "name" => String.capitalize(id),
          "role" => "part",
          "source" => %{"type" => "primitive", "shape" => "box", "size" => size},
          "transform" => %{"translate" => [0, 0, z]}
        }
      end

      result =
        eval(
          tmp,
          %{
            "name" => "guarded_notes",
            "turns" => ["Add a lid.", "Make the wall thicker."],
            "setup" => %{
              "scene" => %{
                "objects" => [box.("box", [40, 40, 20], 0), box.("lid", [40, 40, 3], 20)]
              }
            },
            "expect" => %{
              "notes_posted" => %{"min" => 1, "max" => 1},
              "notes_on_tweaks_max" => 0
            }
          },
          mcp: &in_process/3,
          keep: true
        )

      assert [%{"turns" => 2, "guard" => [], "error" => nil} = run] = result.runs
      assert File.read!(Path.join(agent, "args_2")) =~ "Make the wall thicker."
      refute File.exists?(Path.join(agent, "args_3"))
      checks = Map.new(run["checks"], &{&1["check"], &1})

      assert %{
               "pass" => true,
               "detail" => "1 notes on the first scripted message (1 to 1)"
             } = checks["notes_posted"]

      assert %{"pass" => true, "detail" => "most notes on a later scripted message: 0"} =
               checks["notes_on_tweaks_max"]
    end

    test "kills a turn that runs past the time limit", %{tmp: tmp, agent: agent} do
      turn(agent, 1, [session("slow"), said("Still thinking."), @done], sleep: 30)

      {micros, result} =
        :timer.tc(fn ->
          eval(
            tmp,
            %{"name" => "slow", "turns" => ["Go."], "expect" => %{"max_minutes" => 0.0025}},
            mcp: &offline/3
          )
        end)

      assert micros < 20_000_000
      assert [%{"stopped" => "hit the run's time limit", "passed" => false} = run] = result.runs
      assert [%{"check" => "max_minutes"}] = Enum.reject(run["checks"], & &1["pass"])

      statuses =
        for %{"kind" => "status", "text" => t} <-
              Clay.Chat.history(Clay.Projects.get!(run["slug"])),
            do: t

      assert statuses == ["Stopped: the eval's time limit for this run."]
    end
  end
end
