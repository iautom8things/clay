defmodule Clay.AgentGuardTest do
  # The agent CLI and the workspace are app config.
  # shared: application config claude, narrator, screen_chat, template_router and related settings is global
  use Clay.DataCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.{Agent, Chat, History, Mechanics, Projects, Scene}
  alias Clay.Agent.Guard
  alias Clay.Mechanics.Spec
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  import Clay.FakeAgentCLI

  @lid_free %{
    "code" => "free",
    "severity" => "error",
    "objects" => ["lid"],
    "state" => "rest",
    "message" => "lid: at rest, nothing holds it down. It lifts straight up (+Z).",
    "fix" => "Add a joint that holds it."
  }
  @gravity %{
    "code" => "gravity_only",
    "severity" => "warning",
    "objects" => ["main"],
    "state" => "rest",
    "message" => "main: only gravity keeps it on mount (main_mount).",
    "fix" => "Add a catch, or ask the user to accept it."
  }
  @jams %{
    "code" => "jams",
    "severity" => "warning",
    "objects" => ["tray"],
    "message" => "tray: guided along 46 mm but 153 mm across.",
    "fix" => nil
  }

  @scene %{
    "version" => 1,
    "objects" => [
      %{
        "id" => "box",
        "name" => "Box",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 40, 20]}
      },
      %{
        "id" => "lid",
        "name" => "Snap lid",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [40, 40, 3]},
        "transform" => %{"translate" => [0, 0, 20]}
      }
    ]
  }

  test "due?/1 only rechecks a missing or stale report" do
    assert Guard.due?(nil)
    assert Guard.due?(%{"stale" => true})
    refute Guard.due?(%{"stale" => false})
  end

  describe "run/3 and Clay.Agent" do
    setup do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "clay_guard_#{System.pid()}_#{System.unique_integer([:positive])}"
        )

      originals =
        for key <- [
              :workspace,
              :claude,
              :codex,
              :screen_chat,
              :template_router,
              :agent_guard_hold,
              :agent_guard_check
            ],
            do: {key, Application.fetch_env(:clay, key)}

      Application.put_env(:clay, :workspace, tmp)
      Application.put_env(:clay, :screen_chat, false)
      Application.put_env(:clay, :template_router, enabled: false)
      # These tests hold the check on purpose; the hold test shortens it.
      Application.put_env(:clay, :agent_guard_hold, to_timeout(minute: 1))

      on_exit(fn ->
        restore_env(originals)
        History.settle()
        File.rm_rf(tmp)
      end)

      File.mkdir_p!(Path.join(tmp, "zt_guard/.clay"))
      File.write!(Path.join(tmp, "zt_guard/.clay/scene.json"), Jason.encode!(@scene))
      project = Projects.get!("zt_guard")
      %{project: project, tmp: tmp}
    end

    @tag spec: "clay.print_flow.advice"
    test "a missing or stale report runs once and a current report stays cached", %{project: p} do
      check = fn project ->
        send(self(), :checked)
        current_report(project, [@lid_free, @gravity, @jams])
        {:ok, Mechanics.report(project)}
      end

      assert Guard.run(p, check) == :ok
      assert_received :checked
      assert Guard.run(p, fn _ -> flunk("rechecked current advice") end) == :ok
      assert [%{status: :done}, %{status: :done}] = Clay.Jobs.list(p.id)
      assert Mechanics.report(p)["issues"] == [@lid_free, @gravity, @jams]
      assert History.list(p) == []

      write_report(p, Map.put(Mechanics.report(p), "input_hash", "stale"))
      assert Guard.run(p, check) == :ok
      assert_received :checked
    end

    @tag spec: "clay.agent_runtime.turn_ends_after_reply"
    test "a slow check ends the turn after the hold and finishes as its job", %{
      project: p,
      tmp: tmp
    } do
      test = self()
      Application.put_env(:clay, :agent_guard_hold, 100)

      Application.put_env(:clay, :agent_guard_check, fn _project ->
        send(test, {:checking, self()})

        receive do
          :release -> {:ok, %{"summary" => "Check complete."}}
        after
          10_000 -> {:error, "never released"}
        end
      end)

      Projects.update(p, agent_backend: "claude")
      fake_claude(tmp, ":", agent_turn("claude", [], "Thickened the lid."))
      Chat.subscribe(p.id)
      start_supervised!({Agent, p.id})
      assert :ok = Agent.send_message(p.id, "Make the lid thicker")

      assert_receive {:checking, check}, 10_000
      assert_receive {:chat, %{"kind" => "turn_end"}}, 5_000
      assert_receive {:agent, :idle}, 5_000
      assert Agent.status(p.id) == :idle
      assert [%{kind: "assembly check", status: :running}] = Clay.Jobs.list(p.id)

      send(check, :release)
      assert_receive {:job, %{kind: "assembly check", status: :done}}, 5_000
    end

    @tag spec: "clay.print_flow.advice"
    test "a failed check is an operational job error and never an agent prompt", %{project: p} do
      assert Guard.run(p, fn _ -> {:error, "checker unavailable"} end) == :ok
      assert [%{status: :error, message: "checker unavailable"}] = Clay.Jobs.list(p.id)
      assert Chat.history(p) == []
    end

    for {backend, outcome} <- [{"claude", :advice}, {"codex", :ok}] do
      @tag :drafting_comments
      @tag :openscad
      @tag comment_guard: outcome
      @tag spec: "clay.drafting_comments.none_lost"
      test "#{backend} keeps comments through a held guard and #{outcome}", %{
        project: p,
        tmp: tmp,
        comment_guard: outcome
      } do
        backend = unquote(backend)

        originals =
          Map.new(
            [:codex, :narrator, :screen_chat, :template_router],
            &{&1, Application.fetch_env(:clay, &1)}
          )

        Application.put_env(:clay, :narrator, enabled: true, gap: 60_000)
        Application.put_env(:clay, :screen_chat, false)
        Application.put_env(:clay, :template_router, enabled: false)

        on_exit(fn -> restore_env(originals) end)

        Projects.update(p, agent_backend: backend)
        assert {:ok, _} = Clay.Assembly.render(p, views: false)
        comments_cli(tmp, backend)
        pid = start_supervised!({Agent, p.id})
        Chat.subscribe(p.id)
        actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}
        item = Chat.append(p, :pad_item, note: "measurement", text: "Pocket", pictures: [])
        assert :ok = Agent.send_message(p.id, "Make the lid thicker")
        comment_ready()
        %{comment_key: old_key} = :sys.get_state(pid)
        assert {:ok, first} = Agent.comment(p.id, item["id"], "Use 2 mm walls")
        first_id = first["id"]
        _ = Clay.MCP.Tools.call("scene", %{}, p.id, actor)
        assert [%{handed: true}] = :sys.get_state(pid).comments

        {:ok, scene} = Scene.read(p)
        hash = Spec.input_hash(p, scene, Scene.cached_anchors(p), sequence: true, objects: nil)

        report = %{
          "input_hash" => hash,
          "options" => %{"sequence" => true, "objects" => nil},
          "summary" => "Guard result.",
          "issues" => if(outcome == :advice, do: [@lid_free], else: [])
        }

        # Hold the real check's per-project lock while the guard waits.
        # A cached report lets it finish after release without replacing Guard.
        lock = {{Mechanics, p.dir}, self()}
        assert :global.set_lock(lock, [node()])
        comment_end(tmp, 1, backend, [done(backend)])
        assert_receive {:agent_activity, nil}, 10_000
        assert %{port: nil, guard: %Task{}} = :sys.get_state(pid)
        assert Agent.status(p.id) == :running
        assert Agent.take_comments(p.id) == nil
        assert {:ok, second} = Agent.comment(p.id, item, "Round the corners")
        second_id = second["id"]
        assert %{content: [%{text: library}]} = Clay.MCP.Tools.call("library", %{}, p.id, actor)
        refute library =~ "[Person's comment,"
        assert comment_states(p, first_id) == []
        assert comment_states(p, second_id) == []

        write_report(p, report)
        :global.del_lock(lock, [node()])
        comment_ready()
        %{comment_key: key} = :sys.get_state(pid)
        assert key != old_key

        assert comment_states(p, first_id) == ["carried"]
        assert comment_states(p, second_id) == ["carried"]

        assert File.read!(Path.join(tmp, "comment_prompt_2")) =~
                 "About the note \"Pocket\": Use 2 mm walls\n\nAbout the note \"Pocket\": Round the corners"

        users = for %{"kind" => "user", "text" => text} <- Chat.history(p), do: text

        assert users == [
                 "Make the lid thicker",
                 "About the note \"Pocket\": Use 2 mm walls",
                 "About the note \"Pocket\": Round the corners"
               ]

        result = Clay.MCP.Tools.call("scene", %{}, p.id, actor)
        refute hd(result.content).text =~ "[Person's comment,"

        assert_received {:agent, :idle}
        comment_end(tmp, 2, backend, [done(backend)])
        assert_receive {:agent, :idle}, 10_000
        assert Agent.status(p.id) == :idle
        assert File.read!(Path.join(tmp, "comment_runs")) == "2\n"
      end
    end

    @tag :openscad
    @tag spec: "clay.print_flow.advice"
    test "Stop interrupts a visible advisory task without starting another CLI", %{
      project: p,
      tmp: tmp
    } do
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      Chat.subscribe(p.id)
      pid = start_supervised!({Agent, p.id})
      start_comment_turn(p, tmp, "claude", "Check the lid")
      lock = {{Mechanics, p.dir}, self()}
      assert :global.set_lock(lock, [node()])

      task_sup = Process.whereis(Clay.TaskSup)
      :erlang.trace_pattern({Clay.Assembly, :check_context, 1}, [{:_, [], [{:return_trace}]}], [])
      :erlang.trace(task_sup, true, [:call, :set_on_spawn])

      try do
        comment_end(tmp, 1, "claude")
        assert_receive {:job, %{kind: "assembly check", status: :running}}, 10_000
        state = :sys.get_state(pid)
        assert %Task{pid: guard} = state.guard
        # Stop after context lookup releases the shared sandbox connection.
        assert_receive {:trace, ^guard, :return_from, {Clay.Assembly, :check_context, 1}, _},
                       10_000

        :erlang.trace(guard, false, [:all])
        assert Agent.status(p.id) == :running
        assert :ok = Agent.stop_turn(p.id)
        assert_receive {:agent, :idle}, 10_000
        assert [%{status: :error, stage: "interrupted"}] = Clay.Jobs.list(p.id)
        assert File.read!(Path.join(tmp, "comment_runs")) == "1\n"
        refute File.exists?(Path.join(tmp, "comment_prompt_2"))
      after
        :erlang.trace(task_sup, false, [:call, :set_on_spawn])
        :erlang.trace_pattern({Clay.Assembly, :check_context, 1}, false, [])
        :global.del_lock(lock, [node()])
      end
    end

    @tag :openscad
    @tag timeout: to_timeout(minute: 5)
    @tag spec: ["clay.print_flow.advice", "clay.print_flow.asked_export"]
    test "requested export creates real bytes with open findings and no extra CLI", %{
      project: p,
      tmp: tmp
    } do
      Chat.subscribe(p.id)
      start_supervised!({Agent, p.id})
      start_comment_turn(p, tmp, "claude", "Export the print files with the lid as it is")
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      current_report(p, [@lid_free, @gravity])
      before = History.fingerprint(p)
      actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}

      result =
        Clay.ExportFixtures.run_export(p, fn ->
          Clay.MCP.Tools.call("export_print", %{"slice" => false}, p.id, actor)
        end)

      refute result.isError, inspect(result.content)
      assert %{"file" => file} = Clay.Export.last(p)
      assert {:ok, <<"PK", _::binary>>} = File.read(Path.join(p.dir, file))
      comment_end(tmp, 1, "claude")
      assert_receive {:agent, :idle}, 10_000
      assert File.read!(Path.join(tmp, "comment_runs")) == "1\n"
      refute File.exists?(Path.join(tmp, "comment_prompt_2"))
      assert History.fingerprint(p) == before
      assert History.list(p) == []
      assert Mechanics.report(p)["issues"] == [@lid_free, @gravity]
    end

    test "a scene that isn't an assembly is left alone", %{project: p} do
      File.write!(Scene.path(p), Jason.encode!(%{@scene | "objects" => [hd(@scene["objects"])]}))
      assert Guard.run(p, fn _ -> flunk("checked a single part") end) == :ok
    end

    for backend <- ["claude"] do
      @tag spec: [
             "clay.print_flow.asked_export",
             "clay.drafting_rule.unfinished_turn_not_done",
             "clay.drafting_rule.only_drafts_means_no_revision"
           ]
      test "#{backend} leaves named pending work without another turn or a revision", %{
        project: p,
        tmp: tmp
      } do
        backend = unquote(backend)
        current_report(p, [])
        Chat.subscribe(p.id)
        start_supervised!({Agent, p.id})
        start_comment_turn(p, tmp, backend, "Try a sliding lid")
        before = History.fingerprint(p)
        add_draft(p)
        comment_end(tmp, 1, backend)
        assert_receive {:agent, :idle}, 10_000
        assert File.read!(Path.join(tmp, "comment_runs")) == "1\n"
        refute File.exists?(Path.join(tmp, "comment_prompt_2"))
        assert History.list(p) == []
        assert History.fingerprint(p) == before

        assert Enum.any?(
                 Chat.history(p),
                 &(&1["kind"] == "status" and
                     String.starts_with?(
                       &1["text"] || "",
                       "Not in your design yet: Spring tab in Sliding lid"
                     ))
               )
      end

      @tag spec: "clay.print_flow.asked_export"
      test "#{backend} reports pending work after ask_user without another turn", %{
        project: p,
        tmp: tmp
      } do
        backend = unquote(backend)
        current_report(p, [])
        Chat.subscribe(p.id)
        start_supervised!({Agent, p.id})
        start_comment_turn(p, tmp, backend)
        add_draft(p)
        actor = %Clay.MCP.LocalActor{tenant_id: p.tenant_id, project_id: p.id}

        assert %{isError: false} =
                 Clay.MCP.Tools.call(
                   "ask_user",
                   %{"question" => "Which lid?", "options" => ["Sliding", "Hook"]},
                   p.id,
                   actor
                 )

        comment_end(tmp, 1, backend)
        assert_receive {:agent, :idle}, 10_000
        assert File.read!(Path.join(tmp, "comment_runs")) == "1\n"

        assert Enum.any?(
                 Chat.history(p),
                 &String.starts_with?(&1["text"] || "", "Not in your design yet:")
               )
      end

      @tag :openscad
      @tag spec: "clay.print_flow.advice"
      test "#{backend} checks Main after the asked copy without another turn",
           %{project: p, tmp: tmp} do
        backend = unquote(backend)
        current_report(p, [])
        Chat.subscribe(p.id)
        start_supervised!({Agent, p.id})
        start_comment_turn(p, tmp, backend)
        {meta, _draft} = add_draft(p)
        assert {:ok, _} = Copy.copy(p, meta["id"], "main", ["spring"], [])
        assert {:ok, _} = Clay.Assembly.render(p, views: false)
        current_report(p, [@lid_free])
        comment_end(tmp, 1, backend)
        assert_receive {:agent, :idle}, 10_000
        assert File.read!(Path.join(tmp, "comment_runs")) == "1\n"
        refute File.exists?(Path.join(tmp, "comment_prompt_2"))
        assert [%{status: :done, kind: "assembly check"}] = Clay.Jobs.list(p.id)
        assert Mechanics.report(p)["issues"] == [@lid_free]
        refute Enum.any?(Chat.history(p), &(&1["kind"] == "note"))
      end

      for local_edit? <- [false, true] do
        @tag library_landing: true
        @tag spec: "clay.drafting_rule.turn_end_check"
        test "#{backend} library landing with local dependency edit #{local_edit?} reports only project writes",
             %{project: p, tmp: tmp} do
          backend = unquote(backend)
          current_report(p, [])
          Chat.subscribe(p.id)
          start_supervised!({Agent, p.id})
          start_comment_turn(p, tmp, backend)
          {meta, draft} = add_draft(p)
          File.mkdir_p!(Path.join(draft.dir, "parts"))
          File.write!(Path.join(draft.dir, "parts/local.scad"), "module shape() { cube(2); }\n")

          File.write!(
            Path.join(draft.dir, "parts/spring.scad"),
            "include <MiniLib/std.scad>\nuse <local.scad>\nshape();\n"
          )

          assert {:ok, _} =
                   Scene.update_object(draft, "spring", %{
                     "source" => %{"type" => "scad", "file" => "parts/spring.scad"}
                   })

          assert {:ok, _} = Copy.copy(p, meta["id"], "main", ["spring"], [])
          assert "parts/local.scad" in Drafts.main_files(p)

          if unquote(local_edit?),
            do: File.write!(Path.join(p.dir, "parts/local.scad"), "module shape() { cube(3); }\n")

          current_report(p, [])
          comment_end(tmp, 1, backend)
          assert_receive {:agent, :idle}, 30_000

          statuses =
            for item <- Chat.history(p),
                item["kind"] == "status",
                String.contains?(item["text"] || "", "files changed outside a draft"),
                do: item["text"]

          assert statuses == []
        end
      end
    end

    for backend <- ["claude", "codex"] do
      @tag :openscad
      @tag spec: "clay.drafting_rule.turn_end_check"
      test "#{backend} reports an outside main write even before a copy and saves its revision",
           %{
             project: p,
             tmp: tmp
           } do
        backend = unquote(backend)
        file = if backend == "codex", do: "parts/lid.scad", else: "shellnew.scad"

        if backend == "codex" do
          File.mkdir_p!(Path.join(p.dir, "parts"))
          File.write!(Path.join(p.dir, file), "cube(2);\n")

          {:ok, _} =
            Scene.update_object(p, "lid", %{"source" => %{"type" => "scad", "file" => file}})
        end

        assert {:ok, _} = History.checkpoint(p, "Before the turn", "user")
        current_report(p, [])
        Chat.subscribe(p.id)
        start_supervised!({Agent, p.id})
        start_comment_turn(p, tmp, backend)
        File.write!(Path.join(p.dir, file), "cube(3);\n")
        {meta, _draft} = add_draft(p)
        assert {:ok, _} = Copy.copy(p, meta["id"], "main", ["spring"], [])
        assert {:ok, _} = Clay.Assembly.render(p, views: false)
        current_report(p, [])

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            comment_end(tmp, 1, backend)
            assert_receive {:agent, :idle}, 10_000
          end)

        refute log =~ "main_moved_outside_copy"
        assert [%{}, %{}] = History.list(p)

        refute Enum.any?(
                 Chat.history(p),
                 &String.contains?(
                   &1["text"] || "",
                   "files changed outside a draft during this turn"
                 )
               )
      end
    end

    @tag spec: ["clay.print_flow.advice", "clay.print_flow.asked_export"]
    test "assembly errors remain visible advice and the asked reply labels the revision",
         %{project: p, tmp: tmp} do
      # A current report with an error, as if the agent had checked and moved on.
      {:ok, scene} = Scene.read(p)
      hash = Spec.input_hash(p, scene, Scene.cached_anchors(p), sequence: true, objects: nil)

      write_report(p, %{
        "input_hash" => hash,
        "options" => %{"sequence" => true, "objects" => nil},
        "summary" => "1 error.",
        "issues" => [@lid_free]
      })

      assert %{"stale" => false} = Mechanics.report(p)

      # The fake writes a file so the asked turn still saves one revision.
      fake = Path.join(tmp, "claude")

      File.write!(fake, """
      #!/bin/sh
      n=$(( $(cat '#{tmp}/count' 2>/dev/null || echo 0) + 1 ))
      echo $n > '#{tmp}/count'
      printf '%s' "$2" > '#{tmp}/prompt_'$n
      echo "cube($n);" > part_$n.scad
      echo '#{Jason.encode!(%{"type" => "system", "subtype" => "init", "session_id" => "fake"})}'
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Turn '$n' done."}]}}'
      echo '#{Jason.encode!(%{"type" => "result", "is_error" => false})}'
      """)

      File.chmod!(fake, 0o755)
      Application.put_env(:clay, :claude, fake)
      Chat.subscribe(Clay.Project.key(p))

      Agent.send_message(p.slug, "Make the lid thicker.")
      assert_receive {:agent, :idle}, 60_000
      assert File.read!(Path.join(tmp, "count")) == "1\n"
      refute File.exists?(Path.join(tmp, "prompt_2"))
      assert [%{status: :done, kind: "assembly check"}] = Clay.Jobs.list(p.id)
      assert Mechanics.report(p)["issues"] == [@lid_free]
      refute Enum.any?(Chat.history(p), &(&1["kind"] == "note"))

      users = for %{"kind" => "user", "text" => t} <- Chat.history(p), do: t
      assert users == ["Make the lid thicker."]
      assert [%{"label" => "Turn 1 done."}, %{"label" => "Before this turn"}] = History.list(p)
    end
  end

  defp write_report(project, report) do
    path = Mechanics.report_path(project)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(report))
  end

  defp current_report(project, issues) do
    scene = Scene.load(project)

    hash =
      Spec.input_hash(project, scene, Scene.cached_anchors(project), sequence: true, objects: nil)

    write_report(project, %{
      "input_hash" => hash,
      "options" => %{"sequence" => true, "objects" => nil},
      "summary" => "Turn check.",
      "issues" => issues
    })
  end

  defp add_draft(project) do
    {:ok, meta} = Drafts.open(project, "Sliding lid")
    draft = Drafts.project(project, meta)

    :ok =
      Scene.save(
        draft,
        Scene.from_map(%{
          "objects" => [
            %{
              "id" => "spring",
              "name" => "Spring tab",
              "role" => "part",
              "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 2]}
            }
          ]
        })
      )

    {meta, draft}
  end
end
