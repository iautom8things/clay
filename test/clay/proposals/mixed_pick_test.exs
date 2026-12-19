defmodule Clay.Proposals.MixedPickTest do
  # shared: application config proposal_check_timeout, proposal_score_fun, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  @moduletag :openscad
  alias Clay.{History, Projects, Proposals, Repo, Scene}
  alias Clay.Proposals.{MixedPick, Round}
  alias Clay.Workpad.Drafts.Copy
  alias Clay.Scene.Object

  @moduletag timeout: 180_000, ownership_timeout: 240_000

  setup do
    tasks = Clay.TestTasks.snapshot()
    score = Application.fetch_env(:clay, :proposal_score_fun)

    Application.put_env(:clay, :proposal_score_fun, fn _, _ ->
      Clay.Proposals.Metrics.unknown("Checks are not the subject of this pick lifecycle test")
    end)

    on_exit(fn ->
      case score do
        {:ok, previous} -> Application.put_env(:clay, :proposal_score_fun, previous)
        :error -> Application.delete_env(:clay, :proposal_score_fun)
      end
    end)

    root = Path.join(System.tmp_dir!(), "mixed-pick-" <> Ecto.UUID.generate())
    old = Application.get_env(:clay, :workspace)
    old_timeout = Application.get_env(:clay, :proposal_check_timeout)
    Application.put_env(:clay, :proposal_check_timeout, 100)
    Application.put_env(:clay, :workspace, root)

    on_exit(fn ->
      Clay.TestTasks.cleanup(tasks)
      Application.put_env(:clay, :workspace, old)

      if old_timeout,
        do: Application.put_env(:clay, :proposal_check_timeout, old_timeout),
        else: Application.delete_env(:clay, :proposal_check_timeout)

      Clay.TestTasks.settle_and_rm_rf!(root)
    end)

    {:ok, main} = Projects.create("Mixed Main")
    File.rm!(Path.join(main.dir, main.main))
    save(main, 10, 10)
    {:ok, _before} = History.checkpoint(main, "Start", "user")
    r = Clay.ProposalFixtures.round!(main, "A base and latch")

    a = fork(main, r, "a", 20, 21)
    b = fork(main, r, "b", 30, 31)
    %{main: main, round: r, a: a, b: b}
  end

  @tag spec: [
         "agents.proposals_mixed_pick.atomic",
         "agents.proposals_mixed_pick.backend_verdict",
         "clay.history.changed_checkpoints"
       ]
  test "mixed Take retains Main edits, persists provenance, keeps the agent and counts no win",
       c do
    Application.delete_env(:clay, :proposal_score_fun)
    Application.put_env(:clay, :proposal_check_timeout, 60_000)
    add_extra(c.main)
    {:ok, _} = History.checkpoint(c.main, "Extra", "user")
    revisions = length(History.list(c.main))
    agent = Projects.get!(c.main.id).agent_backend
    plan = preview(c)
    assert :ok = MixedPick.revalidate(c.main, Proposals.round(c.main, c.round.id), plan)
    assert {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert picked.picked_proposal_id == nil
    assert picked.pick_data["kind"] == "mixed"
    assert picked.pick_data["parts"]["base"]["contender"] == c.a.id
    assert picked.pick_data["parts"]["latch"]["contender"] == c.b.id
    assert picked.pick_data["parts"]["extra"]["contender"] == "main"
    assert is_map(picked.pick_data["advice"]["checks"])
    assert picked.pick_data["advice"]["render_ok"] == true
    assert picked.pick_data["advice"]["objects"] == picked.pick_data["after_objects"]
    assert Projects.get!(c.main.id).agent_backend == agent
    assert length(History.list(c.main)) == revisions + 1
    assert sources(c.main) == {"cube(20);", "cube(31);"}
    assert Scene.get(Scene.load(c.main), "extra")

    assert {:error, "The comparison verdict changed. Preview Take again."} =
             Proposals.pick_mixed(c.main, c.round.id, plan)

    assert length(History.list(c.main)) == revisions + 1
    assert Enum.all?(Proposals.league(Projects.local_scope()), &(&1.won == 0))
  end

  @tag spec: ["agents.proposals_mixed_pick.atomic", "agents.proposals_mixed_pick.conflicts"]
  test "moved Main, lost forks, and stale verdict refuse without changing inputs or History", c do
    plan = preview(c)
    File.write!(Path.join(c.main.dir, "base.scad"), "cube(12);")
    fingerprint = History.fingerprint(c.main)
    revisions = History.list(c.main)
    assert {:error, reason} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert reason =~ "Main changed"
    assert History.fingerprint(c.main) == fingerprint
    assert History.list(c.main) == revisions
    File.write!(Path.join(c.main.dir, "base.scad"), "cube(10);")
    File.rm_rf!(c.a.project.dir)
    reason = "Contender #{c.a.id} is missing, expired, busy or belongs to another Main."
    assert {:error, ^reason} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert sources(c.main) == {"cube(10);", "cube(10);"}
  end

  @tag spec: ["agents.proposals_mixed_pick.undo_repick", "clay.history.restore_and_undo"]
  test "Undo after an unrelated revision and repick retain Main and verdict accounting", c do
    plan = preview(c)
    assert {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, plan)
    add_extra(c.main)
    {:ok, _} = History.checkpoint(c.main, "Later unrelated revision", "user")
    assert {:ok, _} = History.restore(c.main, picked.before_revision)
    assert sources(c.main) == {"cube(10);", "cube(10);"}
    assert Proposals.pick_undone?(c.main, Proposals.round(c.main, c.round.id))
    add_extra(c.main)
    plan = preview(c)
    assert {:ok, repicked} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert sources(c.main) == {"cube(20);", "cube(31);"}
    assert Scene.get(Scene.load(c.main), "extra")
    assert {:ok, _} = History.restore(c.main, repicked.before_revision)
    assert Scene.get(Scene.load(c.main), "extra")
    assert repicked.picked_proposal_id == nil
  end

  @tag spec: "agents.proposals_mixed_pick.undo_repick"
  test "replacement resets an omitted prior choice and partial Take never claims a winner", c do
    assert {:ok, first} = Proposals.pick_mixed(c.main, c.round.id, preview(c))
    assert {:ok, plan} = Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.b.id})
    assert {:ok, next} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert sources(c.main) == {"cube(30);", "cube(10);"}
    assert next.pick_data["kind"] == "partial"
    assert next.picked_proposal_id == nil
    assert {:ok, _} = History.restore(c.main, next.before_revision)
    assert sources(c.main) == {"cube(20);", "cube(31);"}
    assert first.before_revision != next.before_revision
  end

  @tag spec: "agents.proposals_mixed_pick.atomic"
  test "two tabs racing the same preview commit once", c do
    plan = preview(c)
    parent = self()

    children =
      for _ <- 1..2 do
        pid =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 :go -> send(parent, {:result, Proposals.pick_mixed(c.main, c.round.id, plan)})
               end
             end},
            id: make_ref()
          )

        send(pid, :go)
        pid
      end

    assert length(children) == 2
    assert_receive {:result, first}, 120_000
    assert_receive {:result, second}, 120_000
    assert Enum.count([first, second], &match?({:ok, _}, &1)) == 1
    assert length(History.list(c.main)) == 2
  end

  @tag spec: "agents.proposals_mixed_pick.atomic"
  test "durable journal recovery at every publication, history and verdict boundary is idempotent",
       c do
    for boundary <- [
          :before_journal,
          {:publish, "latch.scad"},
          :before_history,
          :before_commit,
          :after_commit
        ] do
      plan = preview(c)
      parent = self()

      task =
        start_supervised!(
          {Task,
           fn ->
             Proposals.pick_mixed(c.main, c.round.id, plan,
               boundary: fn point ->
                 if point == boundary do
                   Clay.TestTasks.forget_pick(c.round.id)
                   send(parent, {:boundary, self()})

                   receive do
                     :never -> :ok
                   end
                 end
               end
             )
           end},
          id: make_ref()
        )

      ref = Process.monitor(task)
      assert_receive {:boundary, ^task}, 120_000
      Process.exit(task, :kill)
      assert_receive {:DOWN, ^ref, :process, ^task, :killed}
      # Recovery reads only durable round/journal bytes, after its writer has died.
      assert :ok = Proposals.recover_pick(c.round.id)
      assert :ok = Proposals.recover_pick(c.round.id)
      recovered = Proposals.round(c.main, c.round.id)
      complete = boundary in [:before_history, :before_commit, :after_commit]

      assert sources(c.main) ==
               if(complete, do: {"cube(20);", "cube(31);"}, else: {"cube(10);", "cube(10);"})

      assert recovered.pick_state == if(complete, do: "picked", else: "failed")

      if complete do
        assert hd(History.list(c.main))["n"] == recovered.before_revision + 1
        assert History.get(c.main, recovered.before_revision)

        if boundary == :after_commit do
          assert {:ok, _} = History.restore(c.main, recovered.before_revision)
        else
          save(c.main, 10, 10)
        end
      end

      # Use a new round generation for each boundary, preserving the original baseline.
      Repo.update!(
        Ecto.Changeset.change(Repo.get!(Round, c.round.id),
          picked_at: nil,
          picked_proposal_id: nil,
          before_revision: nil,
          pick_state: nil,
          pick_data: %{}
        )
      )

      # Counts below compare each attempt with its own before checkpoint.
      :ok = Scene.save(c.main, %Scene{objects: [part("base"), part("latch")]})
    end
  end

  @tag spec: "agents.proposals_mixed_pick.relations"
  test "composition keeps valid cross-source joints and names invalid ones", c do
    scene = Scene.load(c.a.project)

    joints = [
      %{"id" => "valid", "type" => "glue", "a" => "base", "b" => "latch", "purpose" => "Join"},
      %{"id" => "lost", "type" => "glue", "a" => "base", "b" => "extra", "purpose" => "Join"}
    ]

    assert :ok =
             Scene.save(c.a.project, %{
               scene
               | objects: scene.objects ++ [primitive("extra")],
                 joints: joints
             })

    assert {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, preview(c))
    assert Enum.map(Scene.load(c.main).joints, & &1["id"]) == ["valid"]
    assert Enum.any?(picked.pick_data["notices"], &String.contains?(&1, "Dropped joint lost"))
  end

  @tag spec: "agents.proposals_mixed_pick.relations"
  test "an invalid same-ID joint variant cannot hide a valid contender or Main joint", c do
    valid = %{
      "id" => "join",
      "type" => "glue",
      "a" => "base",
      "b" => "latch",
      "purpose" => "Join"
    }

    assert :ok = Scene.save(c.main, %{Scene.load(c.main) | joints: [valid]})
    {:ok, hashes} = Copy.project_hashes(c.main)

    Repo.update!(
      Ecto.Changeset.change(c.round, baseline: Map.put(c.round.baseline, "objects", hashes))
    )

    {first, second, chosen} =
      if c.a.id < c.b.id, do: {c.a, c.b, "base"}, else: {c.b, c.a, "latch"}

    invalid = %{valid | "a" => chosen, "b" => "extra"}
    scene = Scene.load(first.project)

    assert :ok =
             Scene.save(first.project, %{
               scene
               | objects: scene.objects ++ [primitive("extra")],
                 joints: [invalid]
             })

    assert :ok = Scene.save(second.project, %{Scene.load(second.project) | joints: [valid]})
    assert {:ok, _picked} = Proposals.pick_mixed(c.main, c.round.id, preview(c))
    assert Scene.load(c.main).joints == [valid]
  end

  @tag spec: ["agents.proposals_mixed_pick.atomic", "agents.proposals_mixed_pick.conflicts"]
  test "required additions need confirmation and cancelled generations refuse", c do
    scene = Scene.load(c.a.project)

    scene = %{
      scene
      | objects:
          Enum.map(scene.objects, fn object ->
            if object.id == "latch",
              do: %{object | source: %{"type" => "scad", "file" => "base.scad"}},
              else: object
          end)
    }

    assert :ok = Scene.save(c.a.project, scene)
    assert {:ok, plan} = Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.a.id})
    assert plan.required == ["latch"]
    assert {:error, reason} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert reason =~ "Confirm the required additions"
    Repo.update!(Ecto.Changeset.change(c.round, cancelled_at: DateTime.utc_now()))

    assert {:error, reason} =
             Proposals.pick_mixed(c.main, c.round.id, plan, confirmed_required: plan.required)

    assert reason =~ "verdict changed"
    assert sources(c.main) == {"cube(10);", "cube(10);"}
    assert length(History.list(c.main)) == 1
  end

  @tag spec: ["agents.proposals_mixed_pick.atomic", "agents.proposals_mixed_pick.undo_repick"]
  test "a failed replacement restores the previous durable verdict and retries safely", c do
    assert {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, preview(c))
    assert {:ok, plan} = Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.b.id})

    assert {:error, "Could not take parts: publication failed"} =
             Proposals.pick_mixed(c.main, c.round.id, plan,
               boundary: fn
                 {:publish, "latch.scad"} -> raise "publication failed"
                 _ -> :ok
               end
             )

    failed = Proposals.round(c.main, c.round.id)
    assert failed.pick_state == "failed"
    assert failed.pick_data == picked.pick_data
    assert failed.picked_at == picked.picked_at
    assert sources(c.main) == {"cube(20);", "cube(31);"}
    assert {:ok, fresh} = Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.b.id})
    assert {:ok, _} = Proposals.pick_mixed(c.main, c.round.id, fresh)
    assert sources(c.main) == {"cube(30);", "cube(10);"}
  end

  @tag spec: ["agents.proposals_mixed_pick.atomic", "agents.proposals_mixed_pick.conflicts"]
  test "the composed scratch render refuses invalid geometry before claiming Main", c do
    File.write!(Path.join(c.a.project.dir, "base.scad"), "this is not scad;")
    plan = preview(c)

    assert {:error, reason} = MixedPick.prepare(c.main, Proposals.round(c.main, c.round.id), plan)

    assert reason =~
             ~s(Composed parts do not render: %{"base" => "ERROR: Parser error: syntax error in file )

    assert reason =~ "base.scad, line 1"
    assert reason =~ "Can't parse file '"

    assert Proposals.round(c.main, c.round.id).pick_state == nil
    assert sources(c.main) == {"cube(10);", "cube(10);"}
    assert length(History.list(c.main)) == 1
  end

  @tag spec: ["agents.proposals_mixed_pick.relations", "agents.proposals_mixed_pick.undo_repick"]
  test "replacement restores an omitted deletion and its valid baseline joint", c do
    joint = %{
      "id" => "original",
      "type" => "glue",
      "a" => "base",
      "b" => "latch",
      "purpose" => "Join"
    }

    assert :ok = Scene.save(c.main, %{Scene.load(c.main) | joints: [joint]})
    {:ok, before} = History.checkpoint(c.main, "Original joint", "user")
    {:ok, hashes} = Copy.project_hashes(c.main)

    Repo.update!(
      Ecto.Changeset.change(c.round, baseline: %{"objects" => hashes, "revision" => before["n"]})
    )

    scene = Scene.load(c.a.project)

    assert :ok =
             Scene.save(c.a.project, %{
               scene
               | objects: Enum.reject(scene.objects, &(&1.id == "latch"))
             })

    assert {:ok, plan} =
             Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.b.id, "latch" => c.a.id})

    assert {:ok, picked} = Proposals.pick_mixed(c.main, c.round.id, plan)
    refute Scene.get(Scene.load(c.main), "latch")
    assert picked.pick_data["parts"]["latch"]["deleted"]
    assert {:ok, plan} = Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.b.id})
    assert {:ok, _} = Proposals.pick_mixed(c.main, c.round.id, plan)
    assert Scene.get(Scene.load(c.main), "latch")
    assert Scene.load(c.main).joints == [joint]
  end

  defp preview(c) do
    assert {:ok, plan} =
             Proposals.preview_mixed(c.main, c.round.id, %{"base" => c.a.id, "latch" => c.b.id})

    plan
  end

  defp fork(_main, round, name, base, latch) do
    proposal = Enum.at(round.proposals, if(name == "a", do: 0, else: 1))
    project = proposal.project
    Projects.update(project, %{title: "Contender " <> name})
    save(project, base, latch)
    scene = Scene.load(project)

    :ok =
      Scene.save(project, %{
        scene
        | objects: Enum.map(scene.objects, &%{&1 | name: name <> " " <> &1.id})
      })

    proposal
    |> Ecto.Changeset.change(state: :done)
    |> Repo.update!()
    |> Map.put(:project, project)
  end

  defp save(p, base, latch) do
    File.write!(Path.join(p.dir, "base.scad"), "cube(#{base});")
    File.write!(Path.join(p.dir, "latch.scad"), "cube(#{latch});")
    assert :ok = Scene.save(p, %Scene{objects: [part("base"), part("latch")]})
  end

  defp part(id),
    do:
      Object.with_defaults(%Object{
        id: id,
        name: id,
        role: "part",
        source: %{"type" => "scad", "file" => "#{id}.scad"}
      })

  defp primitive(id),
    do: %{part(id) | source: %{"type" => "primitive", "shape" => "box", "size" => [1, 1, 1]}}

  defp add_extra(p),
    do:
      assert(
        :ok =
          Scene.save(p, %{Scene.load(p) | objects: Scene.load(p).objects ++ [primitive("extra")]})
      )

  defp sources(p),
    do: {File.read!(Path.join(p.dir, "base.scad")), File.read!(Path.join(p.dir, "latch.scad"))}
end
