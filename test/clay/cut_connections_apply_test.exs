defmodule Clay.CutConnectionsApplyTest do
  # Applying a cut: atomic commit, crash recovery, idempotency and connection lifecycle.
  # shared: application config plugins_dir is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry
  @moduletag :integration
  import Clay.AccountsFixtures

  alias Clay.{Accounts, CutConnections, CutPlan, History, Project, Scene}
  alias Clay.CutPlan.Inspections
  alias Clay.Plugins.{Run, Runs}
  alias Clay.Projects.Record
  alias Clay.Scene.Object

  @moduletag spec: "clay.cut_plans.result_references"

  setup_all do
    original = Application.fetch_env!(:clay, :plugins_dir)
    dir = Path.join(System.tmp_dir!(), "clay-cut-apply-#{System.unique_integer([:positive])}")
    File.cp_r!(original, dir)

    for id <- ~w(curve_split split),
        do: File.cp_r!(Path.expand("plugins/#{id}"), Path.join(dir, id))

    Application.put_env(:clay, :plugins_dir, dir)
    Clay.Plugins.Registry.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, original)
      Clay.Plugins.Registry.reload()
      File.rm_rf!(dir)
    end)
  end

  @mp1 "@cut/0/model-piece/1"
  @c0 "@cut/0/connector/0"
  @neck_snap %{
    "cuts" => [%{"axis" => "z", "at" => 111}],
    "joint" => "snap",
    "connector" => "none",
    "allow_exterior_changes" => true
  }

  setup_all do
    if System.find_executable("uv"),
      do: planned_template(),
      else: %{planned_template: nil}
  end

  defp planned_template do
    owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Repo,
        shared: true,
        ownership_timeout: to_timeout(minute: 5)
      )

    :ok = Supervisor.terminate_child(Clay.Supervisor, Inspections)
    start_supervised!({Inspections, test_controller: self()}, id: :template_inspections)

    try do
      planned = project_fixture()
      figure(planned.project, "neck", "neck(24)")
      {run, m} = plan!(planned.project, "split", "neck", @neck_snap)
      {:ok, bundle} = CutPlan.lookup(planned.scope, planned.project, run["candidate"])

      planned =
        Map.merge(planned, %{
          candidate: run["candidate"],
          bundle: bundle,
          m: m,
          plan_run: run["id"]
        })

      History.settle()
      planned_cache = planned.project.dir <> "-planned-cache"
      File.cp_r!(planned.project.dir, planned_cache)
      on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(planned_cache) end)
      %{planned_template: Map.put(planned, :cache, planned_cache)}
    after
      History.settle()
      stop_supervised!(:template_inspections)
      {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Inspections)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end
  end

  describe "applying a cut" do
    @describetag :clay_py
    @describetag spec: "clay.cut_plans.immutable_bundle"
    @describetag timeout: to_timeout(minute: 6)

    # One owner the app's writers and the test's inspection both reach.
    setup %{planned_template: template} do
      :ok = Supervisor.terminate_child(Clay.Supervisor, Inspections)
      on_exit(fn -> {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Inspections) end)
      start_supervised!({Inspections, test_controller: self()})
      clone_fixture(template)
    end

    test "commits exactly the retained bytes, between a Before and an After revision", c do
      accept!(c)
      before = File.read!(Scene.path(c.project))
      revisions = History.list(c.project)

      assert {:ok, run} = apply!(c)
      assert run["status"] == "ok" and run["mode"] == "apply"
      refute Map.has_key?(run, "before")
      assert %{"before" => b, "after" => a} = run["history"]
      assert a > b and run["revision"] == a
      assert length(History.list(c.project)) == length(revisions) + 2
      assert File.read!(revision_scene(c.project, b)) == before
      assert File.read!(revision_scene(c.project, a)) == File.read!(Scene.path(c.project))

      {:ok, staged} =
        CutConnections.stage(Scene.from_map(Jason.decode!(before)), c.bundle, %{
          run: run["id"],
          plugin: c.m
        })

      scene = Scene.load(c.project)
      assert Scene.to_map(scene) == Scene.to_map(staged.scene)
      assert run["cut"] == %{"refs" => staged.ids, "selected" => nil}

      meshes =
        for %Object{source: %{"type" => "mesh", "file" => ".clay/plugins/runs/" <> _ = file}} <-
              scene.objects do
          asset =
            Enum.find(c.bundle["assets"], &(&1["file"] == "outputs/" <> Path.basename(file)))

          assert Runs.sha256(Path.join(c.project.dir, file)) == asset["sha256"]
        end

      assert length(meshes) == map_size(staged.ids)

      assert Runs.get(c.project, run["id"])["status"] == "ok"
      refute File.exists?(Path.join(Runs.dir(c.project, run["id"]), "commit.json"))

      assert {:error,
              %{
                code: "unavailable",
                value: "missing or not accepted",
                bound: "one accepted inspection",
                field: "candidate",
                stage: "owner"
              }} = Inspections.checked_read(c.scope, c.project, c.candidate)

      assert [_card] = cards(c.project, run["id"])

      # The scene keeps its bytes once the bundle store is gone.
      File.rm_rf!(Project.path(c.project, "cut_candidates"))
      assert {:ok, _} = Clay.Assembly.render(c.project, views: false)

      # The same candidate again changes nothing and finds the same run.
      assert {:ok, again} = apply!(c)
      assert again["id"] == run["id"]
      assert length(Runs.list(c.project)) == 2
      assert [_card] = cards(c.project, run["id"])
    end

    @tag spec: "clay.cut_plans.owner_choice"
    test "a development Snap applies in owner mode with a real owner's acceptance and advisory warning",
         c do
      accept!(c, real: true)
      before = File.read!(Scene.path(c.project))

      # The freshness check passed; owner mode applies development Snap with an advisory warning.
      assert {:ok, %{accepted: true, synthetic: false, notices: []}} =
               Inspections.checked_read(c.scope, c.project, c.candidate)

      assert {:ok, run} = apply!(c)
      assert run["status"] == "ok" and run["mode"] == "apply"
      assert File.read!(Scene.path(c.project)) != before
      assert [warning] = CutConnections.development_warnings(c.bundle["record"])
      assert warning =~ "Snap connectors are still in development"
    end

    @tag spec: "clay.cut_plans.complete_freshness"
    test "a Snap Apply refuses as stale at its gate once a file its plan hashed changed", c do
      handle = accept!(c, real: true)
      neck = Path.join(c.project.dir, "neck.stl")
      File.write!(neck, File.read!(neck) <> " ")
      before = File.read!(Scene.path(c.project))

      assert {:error, msg} = apply!(c)

      assert msg ==
               "Nothing changed: neck.stl changed since this cut was planned, so plan it again."

      assert {:ok, %{registered: false, accepted: false}} = Inspections.status(handle)
      assert File.read!(Scene.path(c.project)) == before
      [refused | _] = Runs.list(c.project)
      assert refused["status"] == "stale" and refused["mode"] == "apply"
    end

    test "refuses without the owner's accepted inspection, changing nothing", c do
      before = File.read!(Scene.path(c.project))
      revisions = History.list(c.project)

      assert {:error, msg} = apply!(c)
      assert msg =~ "Nothing changed"
      assert File.read!(Scene.path(c.project)) == before
      assert History.list(c.project) == revisions
      [refused | _] = Runs.list(c.project)
      assert refused["status"] == "rejected" and refused["mode"] == "apply"
      refute File.exists?(Path.join(Runs.dir(c.project, refused["id"]), "out"))
      refute File.exists?(Path.join(Runs.dir(c.project, refused["id"]), "candidate"))

      other = user_scope_fixture()
      args = %{"plugin" => "split", "candidate" => c.candidate}
      assert {:error, msg} = Run.plan(c.project, args)
      assert msg =~ "Only the project's owner"
      assert {:error, msg} = Run.plan(c.project, Map.put(args, "actor", other))
      assert msg =~ "isn't yours"

      assert {:error, "grow plans no cuts, so it has no candidate to apply."} =
               Run.plan(c.project, Map.put(args, "plugin", "grow"))
    end

    @tag spec: "clay.cut_plans.atomic_commit"
    test "a scene edit after the choice was read refuses as stale, and the edit stays", c do
      accept!(c)
      revisions = History.list(c.project)
      job = held(c, :guarded)
      assert {:ok, _} = Scene.update_object(c.project, "neck", %{"color" => "#123456"})
      edited = File.read!(Scene.path(c.project))

      assert {:error, msg} = resume(job)
      assert msg == CutConnections.moved()
      assert File.read!(Scene.path(c.project)) == edited
      assert History.list(c.project) == revisions
      assert [%{"status" => "stale"} | _] = Runs.list(c.project)
    end

    @tag spec: "clay.cut_plans.atomic_commit"
    test "a covered write before the choice is read revokes it", c do
      accept!(c)
      job = held(c, :locked)
      assert {:ok, _} = Scene.update_object(c.project, "neck", %{"color" => "#123456"})
      edited = File.read!(Scene.path(c.project))

      assert {:error, msg} = resume(job)
      assert msg =~ "Nothing changed"
      assert File.read!(Scene.path(c.project)) == edited
    end

    @tag spec: "clay.cut_plans.atomic_commit"
    test "a source or retained file written behind the app's back refuses at the hash pass", c do
      accept!(c)
      before = File.read!(Scene.path(c.project))
      revisions = History.list(c.project)
      source = Path.join(c.project.dir, "neck.stl")
      bytes = File.read!(source)
      job = held(c, :staged)
      File.write!(source, "changed", [:append])

      assert {:error, msg} = resume(job)
      assert msg =~ "neck.stl changed since the cut was planned"
      assert File.read!(Scene.path(c.project)) == before

      # A retained file changed after the gate passed it.
      File.write!(source, bytes)
      job = held(c, :staged)
      [kept | _] = Path.wildcard(Path.join([Runs.dir(c.project, job.run), "out", "*.stl"]))
      File.write!(kept, "changed", [:append])
      assert {:error, msg} = resume(job)
      assert msg =~ "#{Path.basename(kept)} changed since the cut was planned"
      assert File.read!(Scene.path(c.project)) == before
      assert History.list(c.project) == revisions
    end

    @tag spec: "clay.cut_plans.atomic_commit"
    test "a settings write before the choice is read revokes it; one after lands after the cut",
         c do
      printer = Clay.Settings.printer(c.project, nil)["id"]
      handle = accept!(c)
      job = held(c, :staged)
      assert {:ok, _} = Clay.Settings.put_fit(c.project, printer, "petg", %{"press" => 0.11})
      assert {:error, msg} = resume(job)
      assert msg =~ "Nothing changed"

      Inspections.close(handle)
      accept!(c)
      job = held(c, :guarded)
      assert {:ok, _} = Clay.Settings.put_fit(c.project, printer, "petg", %{"press" => 0.13})
      assert {:ok, %{"status" => "ok"}} = resume(job)
      assert Clay.Settings.fit(c.project, printer, "petg")["press"] == 0.13
    end

    @tag spec: "clay.cut_plans.atomic_commit"
    test "a restore waiting on History refuses the committed cut, and a fresh request keeps it",
         c do
      accept!(c)
      {:ok, %{"n" => planned}} = History.checkpoint(c.project, "Planned", "user")
      job = held(c, :guarded)

      restore =
        Task.Supervisor.async_nolink(
          start_supervised!({Task.Supervisor, []}, id: make_ref()),
          fn -> receive do: (:restore -> History.restore(c.project, planned)) end
        )

      assert_history_waits(restore.pid)

      # History stays held from the Before revision through the After one.
      job = step(c, job, :renaming)
      refute lock_free?(c.project, History) or lock_free?(c.project, Scene)
      assert waiting_in?(restore.pid, :global)
      job = step(c, job, :published)
      refute lock_free?(c.project, History)
      assert waiting_in?(restore.pid, :global)

      assert {:ok, run} = resume(job)
      assert {:error, message} = Task.await(restore, :infinity)

      assert message ==
               "Main changed after you asked to restore. Your design is unchanged. Try again."

      assert named?(Scene.path(c.project), run["id"])
      assert named?(revision_scene(c.project, run["history"]["after"]), run["id"])
      refute named?(revision_scene(c.project, run["history"]["before"]), run["id"])

      revisions = History.list(c.project)
      refute Enum.any?(revisions, &(&1["source"] == "restore"))
      refute File.exists?(Project.path(c.project, "history/restored.json"))

      assert {:ok, restored} = History.restore(c.project, planned)
      assert File.read!(Scene.path(c.project)) == File.read!(revision_scene(c.project, planned))
      assert named?(revision_scene(c.project, run["history"]["after"]), run["id"])
      assert named?(revision_scene(c.project, restored["before"]), run["id"])
    end

    @tag spec: "clay.cut_plans.crash_and_idempotency"
    test "a crash before the rename changes nothing, and recovery cleans up once", c do
      before = File.read!(Scene.path(c.project))

      for point <- [:guarded, :renaming] do
        handle = accept!(c)
        job = held(c, point)
        kill(job)
        assert File.read!(Scene.path(c.project)) == before
        assert lock_free?(c.project, History) and lock_free?(c.project, Scene)

        :ok = Run.recover(c.project)
        :ok = Run.recover(c.project)
        run = Runs.get(c.project, job.run)
        assert run["status"] == "error" and run["error"] =~ "Interrupted before the scene changed"
        dir = Runs.dir(c.project, job.run)
        refute Enum.any?(~w(out candidate commit.json), &File.exists?(Path.join(dir, &1)))
        assert [_card] = cards(c.project, job.run)
        assert {:ok, _} = CutPlan.lookup(c.scope, c.project, c.candidate)
        Inspections.close(handle)
      end
    end

    @tag spec: "clay.cut_plans.crash_and_idempotency"
    test "a crash after the rename is published, and recovery finishes it once", c do
      accept!(c)
      revisions = length(History.list(c.project))
      job = held(c, :published)
      kill(job)

      assert named?(Scene.path(c.project), job.run)
      refute Runs.get(c.project, job.run)

      # The next run on the project finishes it first; here that is the same Apply again.
      assert {:ok, again} = apply!(c)
      assert again["id"] == job.run
      :ok = Run.recover(c.project)
      run = Runs.get(c.project, job.run)
      assert run["status"] == "ok"
      assert length(History.list(c.project)) == revisions + 2

      assert File.read!(revision_scene(c.project, run["history"]["after"])) ==
               File.read!(Scene.path(c.project))

      assert [_card] = cards(c.project, job.run)
      refute File.exists?(Path.join(Runs.dir(c.project, job.run), "commit.json"))
    end

    @tag spec: "clay.cut_plans.crash_and_idempotency"
    test "a cut a restore took out before recovery is done; recovery owns only its own copy",
         c do
      accept!(c)
      job = held(c, :published)
      kill(job)
      [%{"n" => before} | _] = History.list(c.project)
      assert {:ok, %{"before" => holding}} = History.restore(c.project, before)
      refute named?(Scene.path(c.project), job.run)

      :ok = Run.recover(c.project)
      run = Runs.get(c.project, job.run)
      assert run["status"] == "ok" and run["history"]["after"] == holding
      assert [_card] = cards(c.project, job.run)

      {:ok, store} = Clay.Projects.safe_path(c.project, Project.path(c.project, "cut_candidates"))
      owned = Path.join(store, ".copy-left")
      foreign = Path.join(c.project.dir, ".copy-left")

      ids =
        for {root, extra} <- [{owned, %{}}, {foreign, %{}}, {nil, %{"outputs" => "x"}}] do
          if root, do: File.mkdir_p!(root)
          id = Runs.create(c.project, "split")
          record = Map.merge(%{"id" => id, "plugin" => "split", "mode" => "apply"}, extra)
          commit = %{"run" => record, "copy_root" => root}
          File.write!(Path.join(Runs.dir(c.project, id), "commit.json"), Jason.encode!(commit))
          id
        end

      :ok = Run.recover(c.project)
      refute File.exists?(owned)
      assert File.dir?(foreign)
      [first, second, bad] = ids
      assert Runs.get(c.project, first)["status"] == "error"
      assert Runs.get(c.project, second)["status"] == "error"
      # A record it can't finish stays for the next run, and blocks nothing else.
      assert File.exists?(Path.join(Runs.dir(c.project, bad), "commit.json"))
      assert :ok = Run.recover(c.project)
    end

    @tag spec: "clay.cut_plans.crash_and_idempotency"
    test "recovery posts no second card for a run whose card went out before the crash", c do
      accept!(c)
      job = held(c, :published)
      kill(job)
      path = Path.join(Runs.dir(c.project, job.run), "commit.json")

      File.write!(
        path,
        path |> File.read!() |> Jason.decode!() |> Map.put("carded", true) |> Jason.encode!()
      )

      :ok = Run.recover(c.project)
      assert Runs.get(c.project, job.run)["status"] == "ok"
      assert cards(c.project, job.run) == []
    end

    @tag spec: "clay.cut_plans.crash_and_idempotency"
    test "a second Apply of the same candidate waits for the first and returns its run", c do
      accept!(c)
      first = held(c, :guarded)
      runs = Enum.sort(File.ls!(Runs.root(c.project)))

      {:ok, plan} =
        Run.plan(c.project, %{"plugin" => "split", "candidate" => c.candidate, "actor" => c.scope})

      second =
        Task.Supervisor.async_nolink(
          start_supervised!({Task.Supervisor, []}, id: make_ref()),
          fn -> receive do: (:apply -> Run.execute(c.project, plan, source: :user)) end
        )

      assert_monitors(second.pid, first.pid)
      assert Enum.sort(File.ls!(Runs.root(c.project))) == runs

      assert {:ok, run} = resume(first)
      assert {:ok, again} = Task.await(second, :infinity)
      assert again["id"] == run["id"]
      assert Enum.sort(File.ls!(Runs.root(c.project))) == runs
    end

    @tag spec: "clay.cut_plans.crash_and_idempotency"
    test "a cancel before the commit wins; one after it doesn't", c do
      handle = accept!(c)
      before = File.read!(Scene.path(c.project))
      job = held(c, :staged)
      assert :ok = Clay.Plugins.cancel(c.project)
      assert {:error, "Cancelled, so nothing changed."} = resume(job)
      assert File.read!(Scene.path(c.project)) == before
      assert Runs.get(c.project, job.run)["status"] == "cancelled"

      # A cancel that arrives while the commit waits on History is its last check.
      Inspections.close(handle)
      handle = accept!(c)
      revisions = History.list(c.project)
      job = held(c, :locked)
      assert :ok = Clay.Plugins.cancel(c.project)
      assert {:error, "Cancelled, so nothing changed."} = resume(job)
      assert File.read!(Scene.path(c.project)) == before
      assert History.list(c.project) == revisions

      Inspections.close(handle)
      accept!(c)
      job = held(c, :published)
      assert :ok = Clay.Plugins.cancel(c.project)
      assert {:ok, run} = resume(job)
      assert run["status"] == "ok"
    end

    @tag spec: "clay.cut_plans.connection_lifecycle"
    test "a later run on a cut piece holds its Remove, and its own revert keeps the cut role",
         c do
      accept!(c)
      assert {:ok, run} = apply!(c)
      key = run["cut"]["refs"][@c0]

      assert {:ok, grow} =
               Run.plan(c.project, %{"plugin" => "grow", "inputs" => %{"object" => "neck"}})

      assert {:ok, _} = execute(c.project, grow)
      grown = File.read!(Scene.path(c.project))

      assert {:ok, plan} = Run.plan(c.project, %{"revert" => key})
      assert {:error, msg} = execute(c.project, plan)
      assert msg =~ "neck was changed by grow after this run"
      assert File.read!(Scene.path(c.project)) == grown

      assert {:ok, plan} = Run.plan(c.project, %{"revert" => "neck"})
      assert {:ok, _} = execute(c.project, plan)
      assert Scene.get(Scene.load(c.project), "neck").derived["cut_role"] == "model-piece"
      assert {:ok, plan} = Run.plan(c.project, %{"revert" => key})
      assert {:ok, _} = execute(c.project, plan)
      refute Scene.get(Scene.load(c.project), key)
    end

    @tag spec: "clay.cut_plans.connection_lifecycle"
    test "Remove of a cut of an earlier cut's piece leaves it hosting that cut's connector", c do
      accept!(c)
      assert {:ok, first} = apply!(c)
      cut = File.read!(Scene.path(c.project))

      %{"bbox" => %{"min" => [_, _, lo], "max" => [_, _, hi]}} =
        Enum.find(Clay.Assembly.manifest(c.project)["objects"], &(&1["id"] == "neck"))

      glue = %{"connector" => "none", "cuts" => [%{"axis" => "z", "at" => (lo + hi) / 2}]}
      {run, _m} = plan!(c.project, "split", "neck", glue)
      {:ok, bundle} = CutPlan.lookup(c.scope, c.project, run["candidate"])
      c = Map.merge(c, %{candidate: run["candidate"], bundle: bundle})
      accept!(c)
      assert {:ok, second} = apply!(c)
      assert second["id"] != first["id"]
      [piece | _] = second["placed"]["added"]

      assert {:ok, plan} = Run.plan(c.project, %{"revert" => piece})
      assert {:ok, _} = execute(c.project, plan)

      assert Scene.to_map(Scene.load(c.project)) ==
               Scene.to_map(Scene.from_map(Jason.decode!(cut)))
    end

    @tag spec: "clay.cut_plans.connection_lifecycle"
    test "Remove from any member takes the whole connection out and keeps later edits", c do
      before = Scene.load(c.project)
      accept!(c)
      assert {:ok, run} = apply!(c)
      key = run["cut"]["refs"][@c0]
      File.cp!(Path.join(c.project.dir, "neck.stl"), Path.join(c.project.dir, "plate.stl"))

      plate = %{
        "id" => "plate",
        "role" => "part",
        "source" => %{"type" => "mesh", "file" => "plate.stl"}
      }

      assert {:ok, _} = Scene.put_object(c.project, plate)

      # A connection loses no member on its own.
      cut = File.read!(Scene.path(c.project))

      for id <- [key, "neck", run["cut"]["refs"][@mp1]] do
        assert {:error, msg} = Scene.remove_object(c.project, id)
        assert msg =~ "is part of the cut #{key} joins"
      end

      assert File.read!(Scene.path(c.project)) == cut
      assert Map.has_key?(run["placed"]["restore"], "print")
      edited = %{"material" => "pla"}
      assert {:ok, _} = Scene.update_object(c.project, "neck", %{"print" => edited})
      assert {:error, msg} = Run.plan(c.project, %{"rerun" => run["cut"]["refs"][@mp1]})
      assert msg =~ "plan it again"

      joint = %{"id" => "glued", "type" => "glue", "a" => "plate", "b" => key, "purpose" => "x"}
      assert {:ok, _} = Scene.change_joints(c.project, &{:ok, &1 ++ [joint]})
      held = File.read!(Scene.path(c.project))
      assert {:ok, plan} = Run.plan(c.project, %{"revert" => key})
      assert {:error, msg} = execute(c.project, plan)
      assert msg =~ "glued joins something"
      assert File.read!(Scene.path(c.project)) == held

      assert {:ok, _} =
               Scene.change_joints(
                 c.project,
                 &{:ok, Enum.reject(&1, fn j -> j["id"] == "glued" end)}
               )

      revisions = length(History.list(c.project))
      assert {:ok, plan} = Run.plan(c.project, %{"revert" => key})
      assert {:ok, removed} = execute(c.project, plan)
      assert removed["before"] == nil and removed["reverted"] == "neck"
      assert length(History.list(c.project)) == revisions + 2

      # The cut is gone and later edits stay: the plate, and piece 0's own print.
      scene = Scene.load(c.project)
      assert Scene.get(scene, "plate")
      assert Scene.get(scene, "neck").print == edited

      expected =
        Enum.map(before.objects, &if(&1.id == "neck", do: %{&1 | print: edited}, else: &1))

      assert Scene.to_map(%{scene | objects: Enum.reject(scene.objects, &(&1.id == "plate"))}) ==
               Scene.to_map(%{before | objects: expected})

      # Only a revision names the run now, which keeps its folder past the newest 20.
      for i <- 1..21 do
        hex = i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")
        File.mkdir_p!(Runs.dir(c.project, "20991231-235959-filler-#{hex}"))
      end

      :ok = Runs.prune(c.project)
      assert File.dir?(Runs.dir(c.project, run["id"]))
      refute File.dir?(Runs.dir(c.project, c.plan_run))

      # Restoring the After revision brings the cut back from the run's own bytes.
      File.rm_rf!(Project.path(c.project, "cut_candidates"))
      assert {:ok, _} = History.restore(c.project, run["history"]["after"])
      restored = Scene.load(c.project)
      assert Scene.get(restored, key).cut_connection["run"] == run["id"]
      assert Object.spares(Scene.get(restored, key)) == 1
    end
  end

  defp accept!(c, opts \\ []) do
    session = Inspections.browser_session(Accounts.generate_user_session_token(c.scope.user))
    pose = Object.to_map(Scene.get(Scene.load(c.project), "neck"))

    {:ok, handle, _} =
      Inspections.test_open(Inspections, c.scope, c.project, pose, session, c.bundle, opts)

    registered = checked!(handle, :register, c.candidate, [])
    checked!(handle, :loaded, acknowledgement(registered), [])
    checked!(handle, :accept, acknowledgement(registered), [])
    handle
  end

  defp apply!(c, extra \\ %{}) do
    args =
      Map.merge(%{"plugin" => "split", "candidate" => c.candidate, "actor" => c.scope}, extra)

    with {:ok, plan} <- Run.plan(c.project, args),
         do:
           Task.async(fn -> Run.execute(c.project, plan, source: :user) end)
           |> Task.await(:infinity)
  end

  # Starts an Apply that stops at `point`; `resume/1` lets it go on.
  defp held(c, point) do
    test = self()

    args = %{
      "plugin" => "split",
      "candidate" => c.candidate,
      "actor" => c.scope,
      "cut_barrier" => test
    }

    {:ok, plan} = Run.plan(c.project, args)

    pid =
      spawn(fn -> send(test, {:applied, self(), Run.execute(c.project, plan, source: :user)}) end)

    wait_for(c.project, pid, point)
  end

  defp wait_for(project, pid, point) do
    receive do
      {:cut_barrier, ^point, ^pid, ref} ->
        root = Runs.root(project)

        [run] =
          for id <- File.ls!(root), File.exists?(Path.join([root, id, "commit.json"])), do: id

        %{pid: pid, ref: ref, run: run}

      {:cut_barrier, _other, ^pid, ref} ->
        send(pid, {:cut_continue, ref})
        wait_for(project, pid, point)

      {:applied, ^pid, result} ->
        flunk("the Apply ended before #{point}: #{inspect(result)}")
    after
      to_timeout(minute: 2) -> flunk("the Apply never reached #{point}")
    end
  end

  defp resume(%{pid: pid, ref: ref}) do
    send(pid, {:cut_continue, ref})
    finish(pid)
  end

  defp finish(pid) do
    receive do
      {:applied, ^pid, result} ->
        result

      {:cut_barrier, _point, ^pid, ref} ->
        send(pid, {:cut_continue, ref})
        finish(pid)
    after
      to_timeout(minute: 2) -> flunk("the Apply never finished")
    end
  end

  defp step(c, %{pid: pid, ref: ref}, point) do
    send(pid, {:cut_continue, ref})
    wait_for(c.project, pid, point)
  end

  # Whether another process could take `module`'s lock on the project now.
  defp lock_free?(project, module) do
    Task.await(
      Task.async(fn ->
        id = {{module, project.dir}, self()}
        free = :global.set_lock(id, [node()], 0)
        if free, do: :global.del_lock(id, [node()])
        free
      end)
    )
  end

  defp kill(%{pid: pid}) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  defp assert_history_waits(pid) do
    :erlang.trace(pid, true, [:send])
    send(pid, :restore)

    try do
      assert_receive {:trace, ^pid, :send, {:"$gen_call", _, {:set_lock, {{History, _}, ^pid}}},
                      _},
                     10_000
    after
      :erlang.trace(pid, false, [:send])
    end
  end

  defp assert_monitors(watcher, target) do
    :erlang.trace_pattern({:erlang, :monitor, 2}, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace(watcher, true, [:call])
    send(watcher, :apply)

    try do
      assert_receive {:trace, ^watcher, :call, {:erlang, :monitor, [:process, ^target]}}, 10_000
      assert_receive {:trace, ^watcher, :return_from, {:erlang, :monitor, 2}, _ref}, 10_000
      assert watcher in elem(Process.info(target, :monitored_by), 1)
    after
      :erlang.trace(watcher, false, [:call])
      :erlang.trace_pattern({:erlang, :monitor, 2}, false, [:local])
    end
  end

  defp waiting_in?(pid, module) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> Enum.any?(frames, &(elem(&1, 0) == module))
      nil -> false
    end
  end

  defp named?(path, run),
    do: run in List.flatten(Regex.scan(Runs.id_pattern(), File.read!(path)))

  defp revision_scene(project, n),
    do: Path.join([History.dir(project), String.pad_leading("#{n}", 4, "0"), "scene.json"])

  defp cards(project, run),
    do: for(%{"kind" => "plugin", "run" => ^run} = e <- Clay.Chat.history(project), do: e)

  defp checked!(handle, action, payload, options) do
    {:ok, check} = Inspections.check(handle, action, payload, options)
    assert_receive {:cut_plan_checked, ^check, {:ok, state}}, 60_000
    state
  end

  defp acknowledgement(state),
    do: %{
      "candidate" => state.binding.candidate,
      "pose" => state.binding.pose,
      "patch" => state.binding.patch,
      "generation" => state.generation,
      "assets" => state.required_assets
    }

  # Runs the plan and stages what it retained, checking staging wrote nothing.

  defp plan!(project, plugin, object, params) do
    assert {:ok, plan} =
             Run.plan(project, %{
               "plugin" => plugin,
               "inputs" => %{"object" => object},
               "params" => params,
               "plan" => true
             })

    assert {:ok, run} = execute(project, plan)
    {run, plan.m}
  end

  # A run holds its project for as long as the process that ran it lives.
  defp execute(project, plan),
    do: Task.async(fn -> Run.execute(project, plan, source: :agent) end) |> Task.await(:infinity)

  # The scene with run ids and cut roles left out, to compare two runs' placements.

  defp project_fixture(id \\ nil, directory \\ nil) do
    tasks = Clay.TestTasks.snapshot()
    scope = user_scope_fixture()

    slug =
      if directory,
        do: Path.basename(directory),
        else: "cut_staging_#{System.unique_integer([:positive])}"

    dir = directory || Path.join(System.tmp_dir!(), slug)
    File.mkdir_p!(Path.join(dir, ".clay"))

    project =
      if id do
        # Reuse the cached template's identity and directory to avoid rerunning geometry.
        record =
          Repo.insert!(%Record{
            id: id,
            tenant_id: scope.tenant_id,
            slug: slug,
            dir: dir,
            agent_backend: "claude",
            agent_sessions: %{}
          })

        %Project{
          id: record.id,
          tenant_id: scope.tenant_id,
          slug: slug,
          dir: dir,
          title: "Cut staging",
          main: "box.scad"
        }
      else
        File.rm_rf!(dir)
        {:ok, project} = Clay.Projects.create(scope, "Cut staging", workspace: dir)
        File.rm!(Path.join(project.dir, project.main))
        Clay.Projects.update(project, main: "box.scad")
      end

    on_exit(fn ->
      Clay.TestTasks.cleanup(tasks)
      File.rm_rf!(dir)
    end)

    %{scope: scope, project: project}
  end

  defp clone_fixture(template) do
    File.rm_rf!(template.project.dir)
    c = project_fixture(template.project.id, template.project.dir)
    File.cp_r!(template.cache, c.project.dir)
    {:ok, bundle} = CutPlan.lookup(c.scope, c.project, template.candidate)

    Map.merge(
      c,
      Map.merge(Map.take(template, [:m, :plan_run, :applied]), %{
        candidate: template.candidate,
        bundle: bundle
      })
    )
  end

  defp figure(project, id, call) do
    file = "#{id}.stl"

    python(
      """
      import numpy as np, trimesh
      mesh = figures.#{call}.to_mesh()
      trimesh.Trimesh(np.asarray(mesh.vert_properties)[:, :3], np.asarray(mesh.tri_verts), process=False).export(sys.argv[2])
      """,
      Path.join(project.dir, file)
    )

    save(project, id, %{"type" => "mesh", "file" => file})
  end

  defp save(project, id, source) do
    scene =
      Scene.from_map(%{
        "version" => 1,
        "objects" => [
          %{"id" => id, "role" => "part", "source" => source, "print" => %{"material" => "petg"}}
        ]
      })

    assert :ok = Scene.save(project, scene)
  end

  defp python(line, arg) do
    code = """
    import importlib.util, json, sys
    spec = importlib.util.spec_from_file_location("figures", sys.argv[1])
    figures = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(figures)
    #{line}
    """

    {out, 0} =
      System.cmd(
        "uv",
        [
          "run",
          "--offline",
          "--quiet",
          "--frozen",
          "--project",
          Application.fetch_env!(:clay, :py_project),
          "python",
          "-c",
          code,
          Path.expand("test/fixtures/cut_connectors/figures.py"),
          arg
        ],
        stderr_to_stdout: true
      )

    out
  end
end
