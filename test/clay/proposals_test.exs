defmodule Clay.ProposalsTest do
  # shared: application config antigravity_dev, proposal_check_timeout, proposal_render_wait_ms, proposal_startup_queue_wait_ms, proposal_startup_wait_ms, workspace is global, and two tests fill or suspend the global proposal turn Queue
  use Clay.DataCase, async: false
  @moduletag area: :history
  @moduletag :integration
  use Oban.Testing, repo: Clay.Repo
  alias Clay.{Agent, Chat, History, Project, Projects, Proposals, Scene}
  alias Clay.Proposals.Outcome
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy
  import Clay.FakeAgentCLI

  setup do
    tasks = Clay.TestTasks.snapshot()
    root = Path.join(System.tmp_dir!(), "clay-proposals-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, root} = Clay.SafePath.resolve(root, ".")
    cli_env = for key <- [:claude, :codex], do: {key, Application.fetch_env(:clay, key)}
    Clay.ProposalCLI.install(root)
    old = Application.get_env(:clay, :workspace)
    Application.put_env(:clay, :workspace, root)

    on_exit(fn ->
      Clay.TestTasks.cleanup(tasks)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Clay.AgentSup),
          {id, _} <- Registry.keys(Clay.AgentRegistry, pid) |> Enum.map(&{&1, nil}),
          {:ok, project} <- [Projects.get(id)],
          String.starts_with?(project.dir, root <> "/"),
          do: DynamicSupervisor.terminate_child(Clay.AgentSup, pid)

      restore_env(cli_env)
      Application.put_env(:clay, :workspace, old)
      Clay.TestTasks.settle_and_rm_rf!(root)
    end)

    {:ok, project} = Projects.create("Proposal test")

    %{
      project: project,
      picks: [
        %{backend: "claude", model: nil, effort: nil},
        %{backend: "codex", model: nil, effort: nil}
      ]
    }
  end

  @tag spec: "agents.proposals.copies"
  test "persists independent hidden projects with the same input files", %{
    project: p,
    picks: picks
  } do
    File.mkdir_p!(Clay.Project.path(p, "drafts/old"))
    File.write!(Clay.Project.path(p, "drafts/old/secret.scad"), "cube(99);")
    assert {:ok, round} = Proposals.start(p, "A small cube", picks)
    assert round.request == "A small cube"
    assert length(round.proposals) == 2
    assert Proposals.latest_open_round(p).id == round.id
    assert Enum.map(Proposals.rounds(p), & &1.id) == [round.id]
    assert Enum.map(Projects.list(), & &1.id) == [p.id]

    for contender <- round.proposals do
      fork = contender.project
      assert fork.parent_id == p.id
      assert {:ok, _scene} = Clay.Scene.read(fork)
      assert {:ok, ^fork} = Projects.get(fork.id)
      assert File.read!(Path.join(fork.dir, p.main)) == File.read!(Path.join(p.dir, p.main))
      refute File.exists?(Clay.Project.path(fork, "drafts/old"))
      refute File.exists?(Clay.Project.path(fork, "proposals"))
    end

    assert Enum.any?(
             Clay.Chat.history(p),
             &(&1["kind"] == "round" and &1["round_id"] == round.id)
           )

    for c <- round.proposals do
      await_ready(c.project)
    end

    assert :ok = Proposals.stop(p, round.id)

    for c <- round.proposals do
      await_idle(c.project)
    end

    assert Proposals.latest_open_round(p) == nil
    assert Enum.all?(Proposals.round(p, round.id).proposals, &(&1.state == :stopped))
  end

  @tag spec: "agents.proposals.limits"
  test "invalid requests and identifiers return useful errors", %{project: p, picks: picks} do
    for {request, lineup, reason} <- [
          {"", picks, "Describe what you want the agents to make"},
          {nil, picks, "Describe what you want the agents to make"},
          {"cube", [], "Choose between 2 and 4 agents"},
          {"cube", picks ++ picks ++ picks, "Choose between 2 and 4 agents"},
          {"cube", [%{}, %{}], "Choose an available agent, model and effort"}
        ] do
      assert {:error, ^reason} = Proposals.start(p, request, lineup)
    end

    for id <- ["../x", nil, 23, %{}] do
      assert Proposals.round(p, id) == nil
      assert :ok = Proposals.stop(p, id)
      assert :ok = Proposals.stop_proposal(p, id)
      assert {:error, "No comparison with that id"} = Proposals.pick(p, id, id)
    end
  end

  @tag spec: "agents.proposals.limits"
  test "refuses non-original projects and malformed image paths before creating a round", %{
    project: p,
    picks: picks
  } do
    for project <- [%{p | id: nil}, %{p | parent_id: Ecto.UUID.generate()}] do
      assert {:error, "Start a comparison from the original project"} =
               Proposals.start(project, "cube", picks)
    end

    for images <- [nil, "image.png", [nil], [%{}]] do
      assert {:error, "Images must be project file paths"} =
               Proposals.start(p, "cube", picks, images)
    end

    assert Proposals.rounds(p) == []
  end

  @tag spec: "agents.proposals.limits"
  test "refuses missing, foreign and internal images without creating a round", %{
    project: p,
    picks: picks
  } do
    internal =
      ~w(.clay/history/0001/image.png .clay/proposals/one/image.png .clay/drafts/one/image.png)

    outside = Path.join(Path.dirname(p.dir), "outside.png")
    File.write!(outside, "outside image")

    for path <- internal do
      File.mkdir_p!(Path.dirname(Path.join(p.dir, path)))
      File.write!(Path.join(p.dir, path), "internal image")
    end

    for image <- ["missing.png", outside | internal] do
      assert {:error, "An attached image is missing or outside this project's inputs"} =
               Proposals.start(p, "cube", picks, [image])

      assert Proposals.rounds(p) == []
    end
  end

  @tag spec: "agents.proposals.isolation"
  test "parallel rounds and refused tool arguments leave Main and siblings alone", %{
    project: p,
    picks: picks
  } do
    assert {:ok, _} = History.checkpoint(p, "Original", "user")
    before = Drafts.main_hashes(p)
    history = History.list(p)
    export_hash = Clay.Export.input_hash(p)
    assert {:ok, first} = Proposals.start(p, "First cube", picks)
    assert {:ok, second} = Proposals.start(p, "Second cube", picks)
    contenders = first.proposals ++ second.proposals
    for c <- contenders, do: await_ready(c.project)
    [own, sibling | _] = contenders
    assert {:ok, actor} = Clay.MCP.Auth.verify_project(Clay.MCP.Auth.token!(own.project))

    for {name, args, target} <- [
          {"update_object",
           %{
             "id" => "main",
             "source" => %{"type" => "primitive", "shape" => "sphere", "d" => 99}
           }, p.id},
          {"open_draft", %{"name" => "Bad", "objects" => ["main"], "draft" => "../../.."},
           sibling.project_id},
          {"add_object",
           %{
             "id" => "outside",
             "draft" => "../../..",
             "role" => "part",
             "source" => %{"type" => "primitive", "shape" => "box", "size" => [99, 99, 99]},
             "render" => false
           }, own.project_id},
          {"new_part",
           %{"id" => "../outside", "draft" => "main", "template" => "hook", "render" => false},
           own.project_id}
        ] do
      result = Clay.MCP.Tools.call(name, args, target, actor)
      assert result.isError, inspect({name, result})
    end

    # A contender's ordinary file writes use its physical copy.
    File.write!(Path.join(own.project.dir, p.main), "cube(12);")

    assert File.read!(Path.join(sibling.project.dir, p.main)) ==
             File.read!(Path.join(p.dir, p.main))

    assert :error = Projects.safe_path(own.project, "../b/" <> p.main)

    for c <- contenders do
      assert {:ok, _} = Drafts.open(c.project, "Owned draft")
      refute File.exists?(Project.path(p, "drafts/owned-draft"))
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    assert Drafts.main_hashes(p) == before
    assert History.list(p) == history
    assert Clay.Export.input_hash(p) == export_hash

    assert :ok = Agent.send_message(p.id, "My own request")
    Chat.subscribe(p.id)
    wait_until(fn -> Enum.any?(Chat.history(p), &(&1["kind"] == "tool")) end)
    [{parent_pid, _}] = Registry.lookup(Clay.AgentRegistry, p.id)

    for c <- contenders do
      [{pid, _}] = Registry.lookup(Clay.AgentRegistry, c.project_id)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    end

    _ = :sys.get_state(Clay.AgentSup)
    assert [{^parent_pid, _published}] = Registry.lookup(Clay.AgentRegistry, p.id)
    assert Agent.status(p.id) == :running
    Clay.ProposalCLI.finish(p, p.agent_backend)
    wait_until(fn -> Agent.status(p.id) == :idle end)
  end

  @tag spec: "agents.proposals.limits"
  test "a round does not start during the parent's turn and starts once it is idle", %{
    project: p,
    picks: picks
  } do
    assert :ok = Agent.send_message(p.id, "My own request")
    Chat.subscribe(p.id)
    wait_until(fn -> Enum.any?(Chat.history(p), &(&1["kind"] == "tool")) end)
    assert Agent.status(p.id) == :running
    before = Drafts.main_hashes(p)

    assert {:error, message} = Proposals.start(p, "A small cube", picks)
    assert message == Proposals.turn_running_message(p)
    assert message =~ "is still working on this project"
    assert message =~ "stop the turn"
    assert Proposals.rounds(p) == []
    assert Drafts.main_hashes(p) == before

    Clay.ProposalCLI.finish(p, p.agent_backend)
    wait_until(fn -> Agent.status(p.id) == :idle end)

    assert {:ok, round} = Proposals.start(p, "A small cube", picks)
    for c <- round.proposals, do: await_ready(c.project)
    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
  end

  @tag spec: "agents.proposals.screens.end"
  test "stop answers busy while a pick holds the project and closed once it is picked", %{
    project: p,
    picks: picks
  } do
    assert {:ok, round} = Proposals.start(p, "A small cube", picks)
    for c <- round.proposals, do: await_ready(c.project)
    owner = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           :global.trans({{Proposals, p.id}, self()}, fn ->
             send(owner, :held)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :held
    assert {:error, :busy} = Proposals.stop(p, round.id)
    refute Proposals.round(p, round.id).cancelled_at

    ref = Process.monitor(holder)
    send(holder, :release)
    assert_receive {:DOWN, ^ref, :process, ^holder, _}

    Clay.Repo.update!(
      Ecto.Changeset.change(Clay.Repo.reload!(round),
        pick_state: "picked",
        picked_proposal_id: hd(round.proposals).id,
        picked_at: DateTime.utc_now()
      )
    )

    assert {:error, :closed} = Proposals.stop(p, round.id)
    refute Proposals.round(p, round.id).cancelled_at
    for c <- round.proposals, do: Proposals.stop_proposal(p, c.id)
    for c <- round.proposals, do: await_idle(c.project)
  end

  @tag spec: "agents.proposals.isolation"
  test "a parent's copy to Main hears about an open round and nothing else does", %{
    project: p,
    picks: picks
  } do
    assert Proposals.main_copy_note(p, ["lid"]) == nil
    assert {:ok, round} = Proposals.start(p, "A small cube", picks)
    for c <- round.proposals, do: await_ready(c.project)

    note = Proposals.main_copy_note(p, ["lid", "base"])
    assert note =~ "A comparison is open on this project"
    assert note =~ "Take refuses a proposal that also changed lid, base"
    # The same way out the list_comparisons briefing gives.
    assert note =~ "unless the person chooses sources by part and replaces Main's version"
    assert Proposals.main_copy_note(hd(round.proposals).project, ["lid"]) == nil

    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
    assert Proposals.main_copy_note(p, ["lid"]) == nil
  end

  @tag spec: "agents.proposals.copies"
  test "a fork copies nested dependencies and images, rewrites absolute inputs and omits prior rounds",
       %{project: p, picks: picks} do
    File.mkdir_p!(Path.join(p.dir, "references"))
    File.write!(Path.join(p.dir, "measurements.md"), "Measured 3.1 mm")
    File.write!(Path.join(p.dir, "references/dimensions.txt"), "42 mm")

    for rel <-
          ~w(.clay/plugins/runs/old/run.json .clay/objects/scan.glb .clay/objects/scan.anchors.json) do
      file = Path.join(p.dir, rel)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "{}")
    end

    File.mkdir_p!(Path.join(p.dir, "src"))
    source = Path.join(p.dir, "src/shape.scad")
    File.write!(source, "cube(8);")
    File.write!(Path.join(p.dir, p.main), "include <#{source}>\n")

    for rel <- ~w(.clay/plugins/runs/old/out/plugin.stl .clay/objects/scan.stl) do
      file = Path.join(p.dir, rel)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "solid mesh\nendsolid mesh\n")
    end

    plugin = %{
      part("plugin", 1)
      | source: %{"type" => "mesh", "file" => ".clay/plugins/runs/old/out/plugin.stl"},
        derived: %{"from" => "original", "plugin" => "test/part", "run" => "old"}
    }

    scan = %{part("scan", 1) | source: %{"type" => "mesh", "file" => ".clay/objects/scan.stl"}}
    original = %{part("original", 1) | role: "source"}
    :ok = Scene.save(p, %Scene{objects: [original, plugin, scan]})
    File.mkdir_p!(Project.media_dir(p))
    photo = Project.path(p, "media/photo.png")
    File.write!(photo, "image")
    assert {:ok, _} = History.checkpoint(p, "Original", "user")
    assert {:ok, first} = Proposals.start(p, "First", picks, [photo])
    assert {:ok, second} = Proposals.start(p, "Second", picks)

    for c <- first.proposals ++ second.proposals do
      await_ready(c.project)

      for rel <-
            ~w(measurements.md references/dimensions.txt .clay/plugins/runs/old/run.json .clay/objects/scan.glb .clay/objects/scan.anchors.json) do
        assert File.read!(Path.join(c.project.dir, rel)) == File.read!(Path.join(p.dir, rel))
      end

      assert File.read!(Path.join(c.project.dir, "src/shape.scad")) == "cube(8);"
      assert File.read!(Path.join(c.project.dir, p.main)) == "include <src/shape.scad>\n"
      assert File.read!(Project.path(c.project, "media/photo.png")) == "image"
      assert {:ok, hashes} = Copy.project_hashes(c.project)
      assert hashes == first.baseline["objects"]
      refute File.exists?(Project.path(c.project, "history"))
      refute File.exists?(Project.path(c.project, "proposals"))
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    assert first.images == [".clay/media/photo.png"]
    assert Enum.all?(Drafts.main_files(p), &(not String.contains?(&1, "/proposals/")))
  end

  @tag spec: ["agents.proposals.limits", "agents.proposals_multicam.queue"]
  test "eight admitted turns leave further contenders queued and stopping one frees a slot", %{
    project: p,
    picks: picks
  } do
    Chat.subscribe(p.id)
    rounds = for _ <- 1..5, do: elem(Proposals.start(p, "Cube", picks), 1)

    wait_until(fn ->
      Enum.count(Enum.flat_map(Proposals.rounds(p), & &1.proposals), &(&1.state == :running)) == 8
    end)

    all = Enum.flat_map(Proposals.rounds(p), & &1.proposals)
    assert Enum.count(all, &(&1.state == :queued)) == 2
    running = Enum.find(all, &(&1.state == :running))
    await_ready(running.project)
    Proposals.stop_proposal(p, running.id)
    await_idle(running.project)

    wait_until(fn ->
      Enum.count(Enum.flat_map(Proposals.rounds(p), & &1.proposals), &(&1.state == :queued)) == 1
    end)

    for r <- rounds, do: Proposals.stop(p, r.id)

    for c <- Enum.flat_map(rounds, & &1.proposals),
        do:
          wait_until(fn ->
            Enum.any?(
              Proposals.rounds(p) |> Enum.flat_map(& &1.proposals),
              &(&1.id == c.id and &1.state == :stopped)
            )
          end)
  end

  @tag spec: ["agents.proposals.metrics", "agents.proposals_multicam.metrics"]
  test "one failed contender leaves its sibling usable and follow-ups refresh metrics", %{
    project: p,
    picks: picks
  } do
    assert {:ok, r} = Proposals.start(p, "A cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    [first, second] = Enum.sort_by(r.proposals, & &1.backend)

    Clay.ProposalCLI.finish(
      first.project,
      first.backend,
      "Could not start.",
      "Signed out. Sign in first."
    )

    await_idle(first.project)
    assert Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == first.id)).state == :failed
    assert Agent.status(second.project_id) == :running
    Clay.ProposalCLI.finish(second.project, second.backend, "A complete cube.")
    await_idle(second.project)
    c = Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == second.id))
    assert c.state == :done
    assert c.metrics["summary"] == "A complete cube."
    assert c.metrics["tool_calls"] == 1
    assert c.metrics["tokens"] == 120
    assert is_number(c.metrics["minutes"])
    assert c.metrics["checks"] == nil
    first_time = c.metrics["started_at"]
    assert :ok = Agent.send_message(c.project_id, "Make it wider")
    await_ready(c.project, 2)

    wait_until(fn ->
      Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == c.id)).state == :running
    end)

    Clay.ProposalCLI.finish(c.project, c.backend, "A wider cube.")

    wait_until(fn ->
      Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == c.id)).state == :done
    end)

    updated = Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == c.id))
    assert updated.metrics["started_at"] != first_time
    assert updated.metrics["summary"] == "A wider cube."
    assert updated.metrics["first_run"] == c.metrics["first_run"]
    assert updated.metrics["changed"] == []
    league = Enum.find(Proposals.league(Projects.local_scope()), &(&1.backend == c.backend))
    assert league.minutes == c.metrics["first_run"]["minutes"]
    assert league.cost_usd == c.metrics["first_run"]["cost_usd"]
    refute Outcome.takeable?(updated)
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "a pick carries changes and removals in one revision, preserves unrelated edits, and Undo restores",
       %{project: p, picks: picks} do
    :ok = Scene.save(p, %Scene{objects: [part("left", 10), part("right", 20)]})
    assert {:ok, r} = Proposals.start(p, "Replace the left part", picks)
    [chosen | _] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    :ok = Scene.save(chosen.project, %Scene{objects: [part("new", 30), part("right", 20)]})
    :ok = Scene.save(p, %Scene{objects: [part("left", 10), part("right", 22)]})
    assert {:ok, _before} = History.checkpoint(p, "My edit", "user")

    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)

    assert {:ok, picked} = Proposals.pick(p, r.id, chosen.id, switch_agent: false)
    assert picked.picked_proposal_id == chosen.id
    assert Scene.get(Scene.load(p), "left") == nil
    assert Scene.get(Scene.load(p), "new").source["size"] == [30, 10, 10]
    assert Scene.get(Scene.load(p), "right").source["size"] == [22, 10, 10]
    assert Projects.get!(p.id).agent_backend == p.agent_backend
    assert length(History.list(p)) == 3

    assert Enum.find(Proposals.league(Projects.local_scope()), &(&1.backend == chosen.backend)).won ==
             1

    assert {:ok, _} = History.restore(p, picked.before_revision)
    assert Scene.get(Scene.load(p), "new") == nil
    assert Scene.get(Scene.load(p), "left").source["size"] == [10, 10, 10]

    assert Enum.find(Proposals.league(Projects.local_scope()), &(&1.backend == chosen.backend)).won ==
             0
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "a collision is refused by object name and a pick can switch agents", %{
    project: p,
    picks: picks
  } do
    :ok = Scene.save(p, %Scene{objects: [part("cube", 10)]})
    assert {:ok, r} = Proposals.start(p, "Bigger cube", picks)
    chosen = Enum.find(r.proposals, &(&1.backend == "codex"))
    for c <- r.proposals, do: await_ready(c.project)
    :ok = Scene.save(chosen.project, %Scene{objects: [part("cube", 20)]})
    :ok = Scene.save(p, %Scene{objects: [part("cube", 15)]})

    for c <- r.proposals do
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    before = History.fingerprint(p)
    assert {:error, message} = Proposals.pick(p, r.id, chosen.id)

    assert message ==
             "Main changed cube since this comparison started. " <>
               "Choose sources by part to replace Main's version."

    assert History.fingerprint(p) == before
    assert Proposals.round(p, r.id).picked_at == nil
    :ok = Scene.save(p, %Scene{objects: [part("cube", 10)]})
    assert {:ok, _} = Proposals.pick(p, r.id, chosen.id)
    adopted = Projects.get!(p.id)
    assert adopted.agent_backend == "codex"
    assert adopted.agent_sessions["codex"] == "proposal-test"
    assert adopted.moved_from == chosen.project.dir
    assert {:error, "This proposal is already in Main"} = Proposals.pick(p, r.id, chosen.id)
  end

  @tag spec: "agents.proposals.metrics"
  test "a blocked scoring task reports an unknown warning without a pass", %{project: p} do
    before = Application.get_env(:clay, :proposal_check_timeout)
    Application.put_env(:clay, :proposal_check_timeout, 1)

    on_exit(fn ->
      if before,
        do: Application.put_env(:clay, :proposal_check_timeout, before),
        else: Application.delete_env(:clay, :proposal_check_timeout)
    end)

    result =
      Clay.Proposals.Metrics.score(p, fn _, _, _ ->
        receive do
          :never -> {:ok, ""}
        end
      end)

    assert result["render_ok"] == nil
    assert result["checks"]["pass"] == 0
    assert result["checks"]["warn"] == 1
    assert hd(result["checks"]["items"])["detail"] =~ "timed out"
  end

  @tag spec: "agents.proposals.retention"
  test "seven-day sweeping retains active forks and keeps verdict data after files expire", %{
    project: p,
    picks: picks
  } do
    picks = [hd(picks), hd(picks)]
    assert {:ok, r} = Proposals.start(p, "Keep these proposals", picks)
    for c <- r.proposals, do: await_ready(c.project)
    future = DateTime.add(DateTime.utc_now(), 8, :day)
    assert :ok = Proposals.sweep(now: future)
    assert Enum.all?(r.proposals, &File.dir?(&1.project.dir))
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
    [chosen | _] = r.proposals
    :ok = Scene.save(chosen.project, %Scene{objects: [part("kept", 12)]})
    assert {:ok, _} = Proposals.pick(p, r.id, chosen.id, switch_agent: false)
    assert :ok = Proposals.sweep(now: future)
    assert File.dir?(chosen.project.dir)

    for c <- r.proposals, c.id != chosen.id do
      refute File.dir?(c.project.dir)
      assert Projects.get(c.project_id) == {:error, :not_found}
    end

    kept = Proposals.round(p, r.id)
    assert kept.picked_proposal_id == chosen.id
    assert length(kept.proposals) == 2
    assert Enum.find(kept.proposals, &(&1.id == chosen.id)).project.id == chosen.project_id

    league = Enum.find(Proposals.league(Projects.local_scope()), &(&1.backend == chosen.backend))
    assert league.won == 1
    assert league.entered == 1
  end

  @tag spec: "agents.proposals.limits"
  test "lineup readiness is honest and hosted and packaged deployments refuse Compare", %{
    project: p,
    picks: picks
  } do
    assert Enum.all?(Proposals.lineup_options(p), & &1.ready?)
    assert Enum.map(Proposals.default_lineup(p), & &1.backend) == Clay.Agent.Backend.names()

    for key <- [:hosted, :local] do
      previous = Application.fetch_env(:clay, key)
      Application.put_env(:clay, key, true)

      try do
        assert {:error, "Compare needs Clay running on a Mac"} = Proposals.start(p, "Cube", picks)
        assert Enum.all?(Proposals.lineup_options(p), &(not &1.ready? and is_binary(&1.reason)))
      after
        restore_env([{key, previous}])
      end

      assert Application.fetch_env(:clay, key) == previous
    end
  end

  @tag spec: "agents.proposals.isolation"
  test "the real launch arguments scope shell writes and tell each contender to work independently",
       %{project: p, picks: picks} do
    assert {:ok, r} = Proposals.start(p, "Cube", picks)

    for c <- r.proposals do
      await_ready(c.project)
      args = Project.path(c.project, "test-args.json") |> File.read!() |> Jason.decode!()

      if c.backend == "claude" do
        settings =
          Enum.at(args, Enum.find_index(args, &(&1 == "--settings")) + 1) |> Jason.decode!()

        assert settings["permissions"]["blockWritesOutsideWorkingDirectories"]
        refute "--setting-sources" in args
        assert settings["sandbox"]["enabled"]
        assert settings["sandbox"]["allowUnsandboxedCommands"] == false
        assert settings["sandbox"]["filesystem"]["denyWrite"] == []

        assert Path.join(Path.expand(c.project.dir), ".clay/tmp") in settings["sandbox"][
                 "filesystem"
               ]["allowWrite"]
      else
        assert Enum.any?(args, &String.starts_with?(&1, "permissions.clay.filesystem="))
        assert "sandbox_mode=\"workspace-write\"" in args
      end

      assert Enum.any?(args, &String.contains?(&1, "working independently on this request"))
    end

    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
  end

  @tag :openscad
  @tag spec: "agents.proposals.metrics"
  test "shared eval scoring reports a broken source as a failed render", %{project: p} do
    File.write!(Path.join(p.dir, p.main), "this is not OpenSCAD [;")
    result = Clay.Proposals.Metrics.score(p)
    assert result["render_ok"] == false
    assert result["checks"]["fail"] > 0
    assert Enum.any?(result["checks"]["items"], &(&1["check"] == "parts" and &1["pass"] == false))
  end

  @tag spec: ["agents.proposals.limits", "agents.proposals.screens.end"]
  test "a paused start leaves chats responsive and survives its caller", %{
    project: p,
    picks: picks
  } do
    assert {:ok, r} = Proposals.start(p, "Original cube", picks)

    for c <- r.proposals do
      await_ready(c.project)
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    root = Path.dirname(p.dir)
    wrapper = Path.join(root, "copy-wrapper")
    File.mkdir_p!(wrapper)
    ready = Path.join(root, "copy-ready")
    gate = Path.join(root, "copy-gate")
    for fifo <- [ready, gate], do: System.cmd("mkfifo", [fifo])

    File.write!(Path.join(wrapper, "cp"), """
    #!/bin/sh
    if mkdir '#{root}/copy-once' 2>/dev/null; then
      printf 'ready' > '#{ready}'
      read -r answer < '#{gate}'
    fi
    exec /bin/cp "$@"
    """)

    File.chmod!(Path.join(wrapper, "cp"), 0o755)
    # Files under 256 KB copy in-process (Clay.Proposals.Files.clone_file!/3);
    # this one is large enough to go through `cp -c`, which the wrapper holds.
    File.write!(Path.join(p.dir, "held.bin"), :binary.copy(<<0>>, 256 * 1024))
    previous = System.get_env("PATH")
    System.put_env("PATH", wrapper <> ":" <> previous)
    supervisor = start_supervised!({Task.Supervisor, []})

    {:ok, gate_io} = File.open(gate, [:read, :write])

    reader =
      Task.Supervisor.async_nolink(supervisor, fn ->
        System.cmd("/bin/cat", [ready]) |> elem(0)
      end)

    task =
      Task.Supervisor.async_nolink(supervisor, fn -> Proposals.start(p, "Another cube", picks) end)

    try do
      receive do
        {ref, "ready"} when ref == reader.ref ->
          Process.demonitor(ref, [:flush])

        {ref, result} when ref == task.ref ->
          flunk("Comparison returned before its copy: #{inspect(result)}")
      after
        30_000 -> flunk("The disk copy did not start")
      end

      c = hd(r.proposals)
      assert :ok = Agent.send_message(c.project_id, "Follow up while a copy waits")
      await_ready(c.project, 2)
      # Finished again, so the new round must end r though its caller is gone.
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
      Task.shutdown(task, :brutal_kill)
    after
      IO.write(gate_io, "continue\n")
      File.close(gate_io)
      Task.shutdown(reader, :brutal_kill)
      System.put_env("PATH", previous)
    end

    wait_until(fn -> Enum.any?(Proposals.rounds(p), &(&1.id != r.id)) end)
    second = Enum.find(Proposals.rounds(p), &(&1.id != r.id))
    wait_until(fn -> Proposals.round(p, r.id).cancelled_at end)

    for round <- [r, second] do
      Proposals.stop(p, round.id)

      for c <- round.proposals,
          do:
            wait_until(fn ->
              Enum.any?(
                Proposals.rounds(p) |> Enum.flat_map(& &1.proposals),
                &(&1.id == c.id and &1.state in [:done, :failed, :stopped])
              )
            end)
    end
  end

  @tag spec: "agents.proposals.copies"
  test "automatic folder moves wait until proposal copies expire", %{project: p, picks: picks} do
    assert {:ok, r} = Proposals.start(p, "Cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    renamed = Projects.update(p, title: "A new title", move_folder: true)
    assert {:ok, still} = Projects.move_to_title(renamed)
    assert still.dir == p.dir
    assert still.move_folder
    assert Enum.all?(r.proposals, &File.dir?(&1.project.dir))
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
  end

  @tag :openscad
  @tag spec: "agents.proposals.copies"
  test "the first built object replaces the copied starter box", %{project: p, picks: picks} do
    assert {:ok, _} = Clay.Assembly.render(p, views: false)
    assert {:ok, r} = Proposals.start(p, "A small cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    c = hd(r.proposals)
    assert [_ | _] = Clay.Assembly.manifest(c.project)["objects"]
    assert File.regular?(Project.path(c.project, "out/adopt/main.stl"))
    assert {:ok, draft} = Drafts.open(c.project, "Cube")
    working = Drafts.project(c.project, draft)
    :ok = Scene.save(working, %Scene{objects: [part("cube", 20)]})
    assert {:ok, result} = Copy.copy(c.project, draft["id"], "main", ["cube"], [])
    assert result.copied == ["cube"]
    assert Enum.map(Scene.load(c.project).objects, & &1.id) == ["cube"]
    assert Enum.map(Scene.load(p).objects, & &1.id) == ["main"]
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
  end

  @tag :openscad
  @tag spec: "agents.proposals.landing"
  test "a turn that ends with its work only in its working draft leaves that work to Take", %{
    project: p,
    picks: picks
  } do
    assert {:ok, _} = Clay.Assembly.render(p, views: false)
    before = Drafts.main_hashes(p)
    assert {:ok, r} = Proposals.start(p, "A small cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    c = hd(r.proposals)
    draft_id = draw_working_draft(c.project)

    Clay.ProposalCLI.finish(c.project, c.backend)
    await_idle(c.project)
    # The copy follows the saved turn state.
    wait_until(fn ->
      "cube" in (Repo.get!(Clay.Proposals.Proposal, c.id).metrics["changed"] || [])
    end)

    proposal = Repo.get!(Clay.Proposals.Proposal, c.id)
    assert proposal.metrics["uncopied"] == []
    assert Outcome.takeable?(%{proposal | project: c.project})
    assert Enum.map(Scene.load(c.project).objects, & &1.id) == ["cube"]
    assert {%{"id" => ^draft_id}, _} = Drafts.working(c.project)
    assert landed_note?(c.project)
    assert Drafts.main_hashes(p) == before

    assert {:ok, _} = Proposals.pick(p, r.id, c.id)
    assert "cube" in Enum.map(Scene.load(p).objects, & &1.id)
    for c <- r.proposals, do: await_idle(c.project)
  end

  @tag :openscad
  @tag spec: "agents.proposals.landing"
  test "a contender cut off by a restart gets its working draft in Main after recovery", %{
    project: p,
    picks: picks
  } do
    assert {:ok, _} = Clay.Assembly.render(p, views: false)
    assert {:ok, r} = Proposals.start(p, "A small cube", picks)

    for c <- r.proposals do
      await_ready(c.project)
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    c = hd(r.proposals)
    draw_working_draft(c.project)
    # The database still says running, as it does when Clay stopped mid-turn.
    Repo.update_all(from(x in Clay.Proposals.Proposal, where: x.id == ^c.id),
      set: [state: :running]
    )

    assert :ok = Proposals.recover(DateTime.utc_now())

    wait_until(fn ->
      "cube" in (Repo.get!(Clay.Proposals.Proposal, c.id).metrics["changed"] || [])
    end)

    proposal = Repo.get!(Clay.Proposals.Proposal, c.id)
    assert proposal.state == :failed
    assert proposal.failure =~ "Clay restarted"
    assert proposal.metrics["uncopied"] == []
    assert Outcome.takeable?(%{proposal | project: c.project})
    assert landed_note?(c.project)
  end

  @tag :openscad
  @tag spec: "agents.proposals.landing"
  test "a contender that changed its Main keeps it when its turn ends", %{
    project: p,
    picks: picks
  } do
    assert {:ok, _} = Clay.Assembly.render(p, views: false)
    assert {:ok, r} = Proposals.start(p, "A small cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    c = hd(r.proposals)
    draft_id = draw_working_draft(c.project)
    :ok = Scene.save(c.project, %Scene{objects: [part("edited", 12)]})

    Clay.ProposalCLI.finish(c.project, c.backend)
    await_idle(c.project)

    # The copy runs one at a time per proposal, so this waits for the turn's own.
    assert Proposals.land(c.id) == :kept
    proposal = Repo.get!(Clay.Proposals.Proposal, c.id)
    assert proposal.metrics["uncopied"] == ["Cube"]
    assert Enum.map(Scene.load(c.project).objects, & &1.id) == ["edited"]
    assert {%{"id" => ^draft_id}, _} = Drafts.working(c.project)
    refute landed_note?(c.project)

    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
  end

  # A draft whose rendered "cube" replaces the starter box, so the contender's
  # tile draws it over an unchanged Main.
  defp draw_working_draft(project) do
    assert {:ok, draft} = Drafts.open(project, "Cube")
    working = Drafts.project(project, draft)
    :ok = Scene.save(working, %Scene{objects: [part("cube", 20)]})
    assert {:ok, _} = Clay.Assembly.render(working, views: false)
    assert {%{"id" => id}, _manifest} = Drafts.working(project)
    assert id == draft["id"]
    id
  end

  defp landed_note?(project) do
    Enum.any?(
      Chat.history(project),
      &(&1["kind"] == "status" and
          &1["text"] =~ ~s(Clay copied draft "Cube" into this proposal's Main))
    )
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "a proposal that no longer renders cannot replace Main", %{project: p, picks: picks} do
    before = Drafts.main_hashes(p)
    assert {:ok, r} = Proposals.start(p, "A cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    chosen = hd(r.proposals)
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
    File.write!(Path.join(chosen.project.dir, chosen.project.main), "broken OpenSCAD [;")
    assert {:error, message} = Proposals.pick(p, r.id, chosen.id)
    assert message =~ "render"
    assert Drafts.main_hashes(p) == before
    assert Proposals.round(p, r.id).picked_at == nil
  end

  @tag spec: "agents.proposals.retention"
  test "a follow-up cannot start while its expired files are being retired", %{
    project: p,
    picks: picks
  } do
    assert {:ok, r} = Proposals.start(p, "Cube", picks)

    for c <- r.proposals do
      await_ready(c.project)
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    ids = Enum.map(r.proposals, & &1.project_id)
    assert :ok = Clay.Proposals.Queue.retire(ids)

    try do
      c = hd(r.proposals)
      assert :ok = Agent.send_message(c.project_id, "One more change")

      assert_receive {:chat,
                      %{
                        "kind" => "status",
                        "text" =>
                          "This proposal copy expired. Start another comparison in its original project."
                      }},
                     30_000

      assert Enum.all?(Proposals.round(p, r.id).proposals, &(&1.state == :done))
    after
      Clay.Proposals.Queue.finish_retiring(ids)
    end
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "an asynchronous pick survives its caller, supports empty Main Undo, and can be picked again",
       %{project: p, picks: picks} do
    File.rm!(Path.join(p.dir, p.main))
    File.rm(Clay.Scene.path(p))
    p = Projects.update(p, main: nil)
    assert {:ok, r} = Proposals.start(p, "Make a small box", picks)
    [chosen | _] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    :ok = Scene.save(chosen.project, %Scene{objects: [part("chosen", 12)]})
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
    test_pid = self()
    # Hold the checkpoint lock until the initiating process has gone away.
    blocker =
      start_supervised!(
        {Task,
         fn ->
           History.hold(p, "user", fn _ ->
             send(test_pid, :history_locked)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    blocker_ref = Process.monitor(blocker)

    assert_receive :history_locked

    caller =
      spawn(fn ->
        send(
          test_pid,
          {:initiated, Proposals.pick_async(p, r.id, chosen.id, switch_agent: false)}
        )

        exit(:shutdown)
      end)

    monitor = Process.monitor(caller)
    assert_receive {:initiated, :ok}, 30_000
    assert_receive {:DOWN, ^monitor, :process, ^caller, :shutdown}
    assert Proposals.round(p, r.id).pick_state == "picking"

    assert {:error, "This comparison is already picking"} =
             Proposals.pick_async(p, r.id, chosen.id)

    send(blocker, :release)
    assert_receive {:DOWN, ^blocker_ref, :process, ^blocker, :normal}
    wait_until(fn -> Proposals.round(p, r.id).pick_state == "picked" end)
    picked = Proposals.round(p, r.id)
    assert Scene.get(Scene.load(p), "chosen")
    assert {:ok, _} = History.restore(p, picked.before_revision)
    refute Scene.get(Scene.load(p), "chosen")
    assert Proposals.round(p, r.id).pick_state == "picked"
    assert {:ok, repicked} = Proposals.pick(p, r.id, chosen.id, switch_agent: false)
    assert repicked.picked_proposal_id == chosen.id
  end

  @tag spec: "agents.proposals.pick"
  test "an answer waiting for a turn slot keeps a repick of its proposal waiting", %{
    project: p,
    picks: picks
  } do
    {asked, other, r} = settled_round(p, picks)

    # The person picked the other proposal and is choosing again.
    assert {:ok, _} = Proposals.pick(p, r.id, other.id, switch_agent: false)
    assert {:ok, plan} = Proposals.preview_mixed(p, r.id, %{"chosen" => asked.id})

    # Proposal turns in other rounds hold every slot, so the answer waits for one.
    slots = fill_turn_slots(p)

    try do
      assert :ok = Agent.answer(asked.project_id, "Hinged", true)
      assert Agent.status(asked.project_id) == :queued

      # Per-part Take first: a refused whole pick records itself on the round,
      # which makes the plan stale.
      assert {:error, "Wait for the current turns to finish before taking parts"} =
               Proposals.pick_mixed(p, r.id, plan, confirmed_required: plan.required)

      assert {:error, "Wait for the proposal's current turn to finish"} =
               Proposals.pick(p, r.id, asked.id, switch_agent: false)
    after
      Agent.stop_turn(asked.project_id)
      for id <- slots, do: Clay.Proposals.Queue.release(id)
    end
  end

  @tag spec: "agents.proposals.pick"
  test "a message the pick holds back on the parent still lets the pick land", %{
    project: p,
    picks: picks
  } do
    {chosen, _other, r} = settled_round(p, picks)
    Chat.subscribe(p.id)
    queue = Process.whereis(Clay.Proposals.Queue)

    # The pick waits on the suspended Queue after its claim, before it checks
    # the agents, so the message reaches the parent while the round is picking.
    :ok = :sys.suspend(queue)

    try do
      assert :ok = Proposals.pick_async(p, r.id, chosen.id, switch_agent: false)
      assert :ok = Agent.send_message(p.id, "Make it red")
      assert Agent.status(p.id) == :queued
      # Compare names the wait for what it is: no turn runs yet.
      assert {:error, "A pick is landing on this project." <> _} =
               Proposals.start(p, "A cube", picks)
    after
      :sys.resume(queue)
    end

    wait_until(fn -> Proposals.round(p, r.id).pick_state in ["picked", "failed"] end)
    picked = Proposals.round(p, r.id)
    assert {picked.pick_state, picked.pick_error} == {"picked", nil}
    assert Scene.get(Scene.load(p), "chosen")

    # The pick done, the held message starts its turn.
    wait_until(fn -> Enum.any?(Chat.history(p), &(&1["kind"] == "tool")) end)
    Clay.ProposalCLI.finish(p, p.agent_backend)
    wait_until(fn -> Agent.status(p.id) == :idle end)
  end

  @tag spec: "agents.proposals.pick"
  test "a message held back across a per-part Take that fails runs once the Take ends", %{
    project: p,
    picks: picks
  } do
    {chosen, _other, r} = settled_round(p, picks)
    assert {:ok, plan} = Proposals.preview_mixed(p, r.id, %{"chosen" => chosen.id})
    Chat.subscribe(p.id)
    queue = Process.whereis(Clay.Proposals.Queue)
    # The Take waits on the suspended Queue after its claim, as the whole pick does.
    :ok = :sys.suspend(queue)

    try do
      assert :ok =
               Proposals.pick_mixed_async(p, r.id, plan,
                 confirmed_required: plan.required,
                 boundary: fn
                   :before_prepare -> raise "boom"
                   _point -> :ok
                 end
               )

      assert :ok = Agent.send_message(p.id, "Make it red")
      assert Agent.status(p.id) == :queued
    after
      :sys.resume(queue)
    end

    wait_until(fn -> Proposals.round(p, r.id).pick_state in ["picked", "failed"] end)
    assert Proposals.round(p, r.id).pick_error == "Could not take parts: boom"

    # The Take over, the held message starts its turn.
    wait_until(fn -> Enum.any?(Chat.history(p), &(&1["kind"] == "tool")) end)
    Clay.ProposalCLI.finish(p, p.agent_backend)
    wait_until(fn -> Agent.status(p.id) == :idle end)

    # Nothing is left waiting, so the next Take goes ahead.
    assert {:ok, plan} = Proposals.preview_mixed(p, r.id, %{"chosen" => chosen.id})

    assert {:ok, %{pick_state: "picked"}} =
             Proposals.pick_mixed(p, r.id, plan, confirmed_required: plan.required)
  end

  @tag spec: "agents.proposals.pick"
  test "a contender's message held back across a per-part Take runs once the Take lands", %{
    project: p,
    picks: picks
  } do
    {chosen, other, r} = settled_round(p, picks)
    assert {:ok, plan} = Proposals.preview_mixed(p, r.id, %{"chosen" => chosen.id})
    Chat.subscribe(p.id)
    Chat.subscribe(other.project_id)
    queue = Process.whereis(Clay.Proposals.Queue)
    :ok = :sys.suspend(queue)

    try do
      assert :ok = Proposals.pick_mixed_async(p, r.id, plan, confirmed_required: plan.required)
      assert :ok = Agent.send_message(other.project_id, "Make it taller")
      assert Agent.status(other.project_id) == :queued
    after
      :sys.resume(queue)
    end

    wait_until(fn -> Proposals.round(p, r.id).pick_state in ["picked", "failed"] end)
    assert Proposals.round(p, r.id).pick_state == "picked"

    # The Take landed, and the contender's message starts its turn.
    wait_until(fn -> Enum.any?(Chat.history(other.project), &(&1["kind"] == "tool")) end)
    Clay.ProposalCLI.finish(other.project, other.backend)
    wait_until(fn -> Agent.status(other.project_id) == :idle end)
  end

  # A round whose agents never ran: each proposal changed Main to one part of
  # its own, and both ended.
  defp settled_round(p, picks) do
    assert {:ok, r} = Proposals.start(p, "Make a small box", picks, [], dispatch: false)
    [first, other] = r.proposals
    :ok = Scene.save(first.project, %Scene{objects: [part("chosen", 12)]})
    :ok = Scene.save(other.project, %Scene{objects: [part("other", 14)]})
    for c <- r.proposals, do: Repo.update!(Ecto.Changeset.change(Repo.reload!(c), state: :done))
    {first, other, r}
  end

  # Admits stand-in proposal turns until the Queue refuses one, so the next
  # proposal message waits for a slot. Each holds its slot until released.
  defp fill_turn_slots(p, slots \\ []) do
    id = Ecto.UUID.generate()

    if Clay.Proposals.Queue.admit(%Project{id: id, parent_id: p.id, slug: id, dir: p.dir}),
      do: fill_turn_slots(p, [id | slots]),
      else: [id | slots]
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "switching keeps the parent's existing conversation and freezes the recorded run", %{
    project: p,
    picks: picks
  } do
    p = Projects.update(p, agent_sessions: %{"codex" => "my-existing-conversation"})
    assert {:ok, r} = Proposals.start(p, "A box", picks)
    chosen = Enum.find(r.proposals, &(&1.backend == "codex"))
    for c <- r.proposals, do: await_ready(c.project)
    :ok = Scene.save(chosen.project, %Scene{objects: [part("chosen", 12)]})

    for c <- r.proposals do
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    assert {:ok, picked} = Proposals.pick(p, r.id, chosen.id)
    parent = Projects.get!(p.id)
    assert parent.agent_sessions["codex"] == "my-existing-conversation"
    assert parent.moved_from == nil
    assert parent.agent_pick_note == nil
    saved = Enum.find(picked.proposals, &(&1.id == chosen.id))
    assert :ok = Agent.send_message(chosen.project_id, "A later tweak")
    await_ready(chosen.project, 2)

    assert Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == chosen.id)).metrics ==
             saved.metrics

    Clay.ProposalCLI.finish(chosen.project, chosen.backend, "A later tweak")
    assert_receive {:agent, :idle}, 30_000

    assert Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == chosen.id)).state ==
             saved.state
  end

  @tag spec: "agents.proposals.isolation"
  test "a proposal cannot change saved shop measurements", %{project: p, picks: picks} do
    assert {:ok, r} = Proposals.start(p, "Use measured material", picks)

    for c <- r.proposals do
      await_ready(c.project)
      assert {:error, reason} = Clay.Laser.put_sheet(c.project, "basswood", %{"thickness" => 3.1})
      assert reason =~ "A proposal can't change your saved shop measurements"
      assert {:error, ^reason} = Clay.Settings.put_fit(c.project, nil, nil, %{"press" => 0.1})
    end

    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
  end

  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "restart recovery restores a partial pick and completes a fully copied pick", %{
    project: p,
    picks: picks
  } do
    for full? <- [false, true] do
      :ok = Scene.save(p, %Scene{objects: [part("before", 8)]})
      assert {:ok, r} = Proposals.start(p, "Replace the box", picks)
      [chosen | _] = r.proposals
      for c <- r.proposals, do: await_ready(c.project)
      :ok = Scene.save(chosen.project, %Scene{objects: [part("after", 12)]})
      Proposals.stop(p, r.id)
      for c <- r.proposals, do: await_idle(c.project)
      assert {:ok, prepared} = Copy.preview_project(chosen.project, p, r.baseline["objects"])
      # Add a source so the interrupted copy can have new inputs and the old scene.
      prepared = put_in(prepared.report.files["new.scad"], "cube(12);")

      {:ok, before} =
        History.checkpoint(p, "Before recovery test", "user")
        |> then(fn
          :unchanged -> {:ok, hd(History.list(p))}
          result -> result
        end)

      test_pid = self()

      task =
        start_supervised!(
          {Task,
           fn ->
             Clay.Proposals.PickJournal.run(
               p,
               prepared,
               before["n"],
               fn _ -> :unchanged end,
               fn data ->
                 send(test_pid, {:staged, data})

                 receive do
                   :continue -> :ok
                 end
               end,
               fn _ -> :ok end
             )
           end},
          id: {:journal, full?}
        )

      task_ref = Process.monitor(task)

      assert_receive {:staged, data}, 30_000

      entries =
        if full?,
          do: data["files"],
          else: Enum.reject(data["files"], &(&1["path"] == ".clay/scene.json"))

      for entry <- entries do
        destination = Path.join(p.dir, entry["path"])
        File.mkdir_p!(Path.dirname(destination))
        File.cp!(Path.join([p.dir, data["dir"], "new", entry["path"]]), destination)
      end

      Process.exit(task, :kill)
      assert_receive {:DOWN, ^task_ref, :process, ^task, :killed}

      Clay.Repo.update!(
        Ecto.Changeset.change(r,
          pick_state: "picking",
          pick_data: Map.merge(data, %{"proposal_id" => chosen.id, "switch_agent" => false})
        )
      )

      :ok = Proposals.recover_pick(r.id)
      recovered = Proposals.round(p, r.id)

      if full? do
        assert recovered.pick_state == "picked"
        assert Scene.get(Scene.load(p), "after")
      else
        assert recovered.pick_state == "failed"

        assert recovered.pick_error ==
                 "Clay restarted during the pick. Your design is as it was before."

        assert Scene.get(Scene.load(p), "before")
        refute File.exists?(Path.join(p.dir, "new.scad"))
      end
    end
  end

  @tag spec: "agents.proposals.metrics"
  test "generic print checks try the saved rotation, accept one island and skip laser parts", %{
    project: p
  } do
    printed = %{part("printed", 10) | print: %{"rotate" => [37, 0, 0]}}

    laser = %{
      part("laser", 10)
      | source: %{"type" => "scad", "file" => p.main},
        laser: %{"material" => "basswood_3"}
    }

    for objects <- [[printed], [printed, laser], [laser]] do
      :ok = Scene.save(p, %Scene{objects: objects})

      result =
        Clay.Eval.Score.proposal(p, fn
          _project, "printability", %{"id" => "printed", "rotate" => [37, 0, 0]} ->
            {:ok, "Islands: 1\nOverhangs steeper than 45: 0 mm²"}

          _project, "printability", %{"id" => "printed"} ->
            {:ok, "Islands: 2\nOverhangs steeper than 45: 0 mm²"}

          _project, "printability", %{"id" => "laser"} ->
            flunk("Laser parts must not get the 3D printability check")

          _project, _tool, _args ->
            {:error, "Not measured in this test"}
        end)

      printable = Enum.find(result["checks"]["items"], &(&1["check"] == "printable"))

      if Enum.any?(objects, &(&1.id == "printed")),
        do: assert(printable["pass"]),
        else: assert(is_nil(printable))
    end
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "a pick records a running loser's final measurements and it can replace the winner", %{
    project: p,
    picks: picks
  } do
    :ok = Scene.save(p, %Scene{objects: []})
    assert {:ok, r} = Proposals.start(p, "Add a box", picks)
    [winner, loser] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    :ok = Scene.save(winner.project, %Scene{objects: [part("first", 12)]})
    :ok = Scene.save(loser.project, %Scene{objects: [part("second", 14)]})
    Clay.ProposalCLI.finish(winner.project, winner.backend)
    await_idle(winner.project)
    assert {:ok, _} = Proposals.pick(p, r.id, winner.id, switch_agent: false)
    await_idle(loser.project)
    stopped = Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == loser.id))
    assert stopped.state == :stopped
    assert stopped.metrics["first_run"]["state"] == "stopped"
    assert is_number(stopped.metrics["minutes"])
    assert is_binary(stopped.metrics["finished_at"])
    assert stopped.metrics["changed"] == ["second"]
    assert stopped.metrics["parts"] == 1
    assert Outcome.takeable?(stopped)
    league = Enum.find(Proposals.league(Projects.local_scope()), &(&1.backend == loser.backend))
    assert league.minutes == nil
    assert {:ok, _} = Proposals.pick(p, r.id, loser.id, switch_agent: false)
    assert Enum.map(Scene.load(p).objects, & &1.id) |> Enum.sort() == ["second"]
  end

  @tag :openscad
  @tag spec: "agents.proposals.retention"
  test "working in a loser refreshes retention at turn start and finish while metrics stay frozen",
       %{project: p, picks: picks} do
    assert {:ok, r} = Proposals.start(p, "A box", picks)
    [winner, loser] = r.proposals

    for c <- r.proposals do
      await_ready(c.project)
      :ok = Scene.save(c.project, %Scene{objects: [part("box", 12)]})
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    assert {:ok, picked} = Proposals.pick(p, r.id, winner.id, switch_agent: false)
    saved = Enum.find(picked.proposals, &(&1.id == loser.id)).metrics
    old = DateTime.add(DateTime.utc_now(), -8, :day)
    import Ecto.Query

    Clay.Repo.update_all(from(x in Clay.Proposals.Round, where: x.id == ^r.id),
      set: [updated_at: old]
    )

    Clay.Repo.update_all(from(x in Clay.Proposals.Proposal, where: x.round_id == ^r.id),
      set: [updated_at: old]
    )

    assert :ok = Agent.send_message(loser.project_id, "Keep working on this copy")
    await_ready(loser.project, 2)
    updated = Clay.Repo.get!(Clay.Proposals.Proposal, loser.id)
    assert DateTime.compare(updated.updated_at, old) == :gt
    assert updated.metrics == saved
    assert :ok = Proposals.sweep()
    assert {:ok, _} = Projects.get(loser.project_id)

    Clay.Repo.update_all(from(x in Clay.Proposals.Proposal, where: x.id == ^loser.id),
      set: [updated_at: old]
    )

    Clay.ProposalCLI.finish(loser.project, loser.backend)
    wait_until(fn -> Agent.status(loser.project_id) == :idle end)
    updated = Clay.Repo.get!(Clay.Proposals.Proposal, loser.id)
    assert DateTime.compare(updated.updated_at, old) == :gt
    assert updated.metrics == saved
    assert :ok = Proposals.sweep()
    assert {:ok, _} = Projects.get(loser.project_id)
  end

  @tag spec: "agents.proposals.metrics"
  test "failed and stopped first runs never enter league medians", %{project: p, picks: picks} do
    assert {:ok, r} = Proposals.start(p, "A box", picks)
    [failed, stopped] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    Clay.ProposalCLI.finish(failed.project, failed.backend, "Failed", "Signed out.")
    await_idle(failed.project)
    Proposals.stop_proposal(p, stopped.id)
    await_idle(stopped.project)
    r = Proposals.round(p, r.id)

    assert Enum.sort(Enum.map(r.proposals, & &1.metrics["first_run"]["state"])) == [
             "failed",
             "stopped"
           ]

    for row <- Proposals.league(Projects.local_scope()) do
      assert row.minutes == nil
      assert row.cost_usd == nil
    end
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "naming the implicit starter does not block a pick", %{project: p, picks: picks} do
    assert hd(Scene.load(p).objects).implicit?
    assert {:ok, r} = Proposals.start(p, "A vial case", picks)
    [chosen | _] = r.proposals

    for c <- r.proposals do
      await_ready(c.project)
      assert Copy.project_hashes(c.project) == {:ok, r.baseline["objects"]}
    end

    p = Projects.update(p, title: "Vial case")
    assert Copy.project_hashes(p) == {:ok, r.baseline["objects"]}
    :ok = Scene.save(chosen.project, %Scene{objects: [part("case", 12)]})
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
    assert {:ok, _} = Proposals.pick(p, r.id, chosen.id, switch_agent: false)
    assert Enum.map(Scene.load(p).objects, & &1.id) == ["case"]
  end

  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "repeated picks replace conflicting objects and preserve each Undo while refusing later edits",
       %{project: p, picks: picks} do
    :ok = Scene.save(p, %Scene{objects: [part("box", 10)]})
    assert {:ok, r} = Proposals.start(p, "Resize the box", picks)
    [a, b] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    :ok = Scene.save(a.project, %Scene{objects: [part("box", 12), part("only_a", 8)]})
    :ok = Scene.save(b.project, %Scene{objects: [part("box", 14), part("only_b", 8)]})
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
    assert {:ok, _} = Proposals.pick(p, r.id, a.id, switch_agent: false)
    before = length(History.list(p))
    assert {:ok, picked} = Proposals.pick(p, r.id, b.id, switch_agent: false)
    assert length(History.list(p)) == before + 1
    assert Scene.get(Scene.load(p), "box").source["size"] == [14, 10, 10]
    refute Scene.get(Scene.load(p), "only_a")
    assert Scene.get(Scene.load(p), "only_b")
    assert {:ok, _} = History.restore(p, picked.before_revision)
    assert Scene.get(Scene.load(p), "box").source["size"] == [12, 10, 10]
    assert {:ok, _} = Proposals.pick(p, r.id, b.id, switch_agent: false)
    assert {:ok, _} = Proposals.pick(p, r.id, a.id, switch_agent: false)
    refute Scene.get(Scene.load(p), "only_b")
    scene = Scene.load(p)

    :ok =
      Scene.save(p, %{
        scene
        | objects: [part("box", 99) | Enum.reject(scene.objects, &(&1.id == "box"))]
      })

    before = History.fingerprint(p)
    assert {:error, reason} = Proposals.pick(p, r.id, b.id, switch_agent: false)

    assert reason ==
             "You changed box after picking. Undo your pick first, or keep your edit and start a new comparison."

    assert Proposals.round(p, r.id).pick_error == reason
    assert Proposals.round(p, r.id).pick_state == "failed"
    assert History.fingerprint(p) == before
  end

  @tag :last_engine_review
  @tag :openscad
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "picking after Undo keeps a new part or an unrelated edit and refuses a real collision", %{
    project: p,
    picks: picks
  } do
    for edit <- [:add, :unrelated, :collision] do
      :ok = Scene.save(p, %Scene{objects: [part("box", 10), part("bracket", 8)]})
      assert {:ok, r} = Proposals.start(p, "Resize the box", picks)
      [a, b] = r.proposals
      for c <- r.proposals, do: await_ready(c.project)

      :ok =
        Scene.save(a.project, %Scene{
          objects: [part("added_a", 6), part("box", 12), part("bracket", 8)]
        })

      :ok = Scene.save(b.project, %Scene{objects: [part("box", 14), part("bracket", 8)]})
      Proposals.stop(p, r.id)
      for c <- r.proposals, do: await_idle(c.project)
      assert {:ok, picked} = Proposals.pick(p, r.id, a.id, switch_agent: false)
      assert {:ok, _} = History.restore(p, picked.before_revision)

      objects =
        case edit do
          :add -> [part("box", 10), part("bracket", 8), part("mine", 6)]
          :unrelated -> [part("box", 10), part("bracket", 99)]
          :collision -> [part("box", 99), part("bracket", 8)]
        end

      :ok = Scene.save(p, %Scene{objects: objects})
      before = History.fingerprint(p)

      if edit == :collision do
        assert {:error, reason} = Proposals.pick(p, r.id, b.id, switch_agent: false)
        assert reason =~ "box"
        refute reason =~ "Undo your pick first"
        assert History.fingerprint(p) == before
      else
        assert {:ok, picked} = Proposals.pick(p, r.id, b.id, switch_agent: false)
        assert Scene.get(Scene.load(p), "box").source["size"] == [14, 10, 10]
        refute Scene.get(Scene.load(p), "added_a")

        if edit == :add,
          do: assert(Scene.get(Scene.load(p), "mine")),
          else: assert(Scene.get(Scene.load(p), "bracket").source["size"] == [99, 10, 10])

        before_replacement = History.fingerprint(p)
        assert {:ok, replaced} = Proposals.pick(p, r.id, a.id, switch_agent: false)

        if edit == :add,
          do: assert(Scene.get(Scene.load(p), "mine")),
          else: assert(Scene.get(Scene.load(p), "bracket").source["size"] == [99, 10, 10])

        assert {:ok, _} = History.restore(p, replaced.before_revision)
        assert History.fingerprint(p) == before_replacement

        scene = Scene.load(p)
        :ok = Scene.save(p, %{scene | objects: [part("later", 4) | scene.objects]})
        before_later = History.fingerprint(p)
        assert {:ok, replaced} = Proposals.pick(p, r.id, a.id, switch_agent: false)
        assert Scene.get(Scene.load(p), "later")
        assert Scene.get(Scene.load(p), "box").source["size"] == [12, 10, 10]
        assert {:ok, _} = History.restore(p, replaced.before_revision)
        assert History.fingerprint(p) == before_later
        assert {:ok, _} = History.restore(p, picked.before_revision)
        assert History.fingerprint(p) == before
      end
    end
  end

  @tag spec: "agents.proposals.retention"
  test "recovery never resends an original request in place of a queued follow-up", %{
    project: p,
    picks: picks
  } do
    assert {:ok, r} = Proposals.start(p, "ORIGINAL REQUEST", picks)

    for c <- r.proposals do
      await_ready(c.project)
      Clay.ProposalCLI.finish(c.project, c.backend)
      await_idle(c.project)
    end

    [chosen | _] = r.proposals
    history = Chat.history(chosen.project)
    Proposals.queued(chosen.project)
    assert :ok = Proposals.recover()
    updated = Clay.Repo.get!(Clay.Proposals.Proposal, chosen.id)
    assert updated.state == :failed
    assert updated.failure == "Clay restarted before your follow-up started. Send it again."
    assert Chat.history(chosen.project) == history
  end

  @tag :openscad
  @tag timeout: 180_000
  @tag spec: ["agents.proposals.pick", "agents.proposals_multicam.whole_take"]
  test "Undo then editing a part from the old pick preserves it when the new proposal leaves it alone",
       %{project: p, picks: picks} do
    design = fn project, box, bracket ->
      for {id, width} <- [{"box", box}, {"bracket", bracket}],
          do: File.write!(Path.join(project.dir, id <> ".scad"), "cube([#{width},10,10]);\n")

      objects =
        for id <- ~w(box bracket),
            do: %{part(id, 10) | source: %{"type" => "scad", "file" => id <> ".scad"}}

      Scene.save(project, %Scene{objects: objects})
    end

    :ok = design.(p, 10, 8)
    assert {:ok, r} = Proposals.start(p, "Resize the box", picks)
    [a, b] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    :ok = design.(a.project, 12, 12)
    :ok = design.(b.project, 14, 8)
    Proposals.stop(p, r.id)
    for c <- r.proposals, do: await_idle(c.project)
    assert {:ok, picked} = Proposals.pick(p, r.id, a.id, switch_agent: false)
    assert {:ok, _} = History.restore(p, picked.before_revision)
    :ok = design.(p, 10, 99)
    assert {:ok, _} = History.checkpoint(p, "My bracket edit", "user")
    assert Proposals.pick_undone?(p, Proposals.round(p, r.id))
    assert {:ok, picked} = Proposals.pick(p, r.id, b.id, switch_agent: false)
    assert File.read!(Path.join(p.dir, "box.scad")) =~ "14"
    assert File.read!(Path.join(p.dir, "bracket.scad")) =~ "99"
    refute Proposals.pick_undone?(p, picked)
  end

  @tag spec: "agents.proposals.limits"
  test "Compare's render deadline leaves no records and permits one retry after rendering", %{
    project: p,
    picks: picks
  } do
    old = Application.get_env(:clay, :proposal_render_wait_ms)

    on_exit(fn ->
      if old,
        do: Application.put_env(:clay, :proposal_render_wait_ms, old),
        else: Application.delete_env(:clay, :proposal_render_wait_ms)
    end)

    Application.put_env(:clay, :proposal_render_wait_ms, 0)
    test_pid = self()

    blocker =
      start_supervised!(
        {Task,
         fn ->
           Clay.Assembly.while_idle(p, fn ->
             send(test_pid, :render_locked)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    ref = Process.monitor(blocker)
    assert_receive :render_locked

    assert {:error, "Your design is still rendering. Try Compare again when it finishes."} =
             Proposals.start(p, "A box", picks)

    assert Proposals.rounds(p) == []
    refute Repo.exists?(Clay.Proposals.Proposal)
    send(blocker, :release)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}

    assert {:ok, round} = Proposals.start(p, "A box", picks)
    assert Enum.map(Proposals.rounds(p), & &1.id) == [round.id]
    assert Repo.aggregate(Clay.Proposals.Round, :count) == 1
    assert Repo.aggregate(Clay.Proposals.Proposal, :count) == length(picks)

    for contender <- round.proposals, do: await_ready(contender.project)
    assert :ok = Proposals.stop(p, round.id)
    for contender <- round.proposals, do: await_idle(contender.project)
  end

  @tag spec: "agents.proposals.metrics"
  test "startup failure reasons use plain words" do
    assert Proposals.start_failure(:history_not_saved) ==
             "Clay couldn't save this proposal's starting point. Try Compare again."

    assert Proposals.start_failure(:submission_interrupted) =~ "couldn't confirm"
    refute Proposals.start_failure({:agent_failure, :badarg}) =~ "badarg"
  end

  @tag spec: "agents.proposals.metrics"
  test "an agent crash keeps a plain reason while its sibling runs", %{project: p, picks: picks} do
    assert {:ok, r} = Proposals.start(p, "A box", picks)
    [first, sibling] = r.proposals
    for c <- r.proposals, do: await_ready(c.project)
    [{pid, _}] = Registry.lookup(Clay.AgentRegistry, first.project_id)
    # Finish its database callback and prevent another checkout before the deliberate kill.
    :ok = :sys.suspend(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    wait_until(fn -> Clay.Repo.get!(Clay.Proposals.Proposal, first.id).state == :failed end)
    failed = Clay.Repo.get!(Clay.Proposals.Proposal, first.id)

    assert failed.failure ==
             "The agent stopped before it finished. Open the proposal to continue."

    assert Agent.status(sibling.project_id) == :running
    Proposals.stop(p, r.id)
    await_idle(sibling.project)
  end

  defp part(id, width) do
    Clay.Scene.Object.with_defaults(%Clay.Scene.Object{
      id: id,
      name: id,
      role: "part",
      source: %{"type" => "primitive", "shape" => "box", "size" => [width, 10, 10]}
    })
  end

  @tag spec: "agents.proposals.waits"
  test "a contender's agent starts after its startup render", %{project: p, picks: picks} do
    put_startup_wait(to_timeout(minute: 1))

    assert {:ok, round} = Proposals.start(p, "A cube", picks)
    for c <- round.proposals, do: Chat.subscribe(c.project_id)
    refute_receive {:agent, :running}, 60

    for c <- round.proposals do
      assert Agent.status(c.project_id) == :idle
      assert Repo.get!(Clay.Proposals.Proposal, c.id).state == :queued
    end

    drained = Oban.drain_queue(queue: :proposal_checks)
    assert drained.success == length(picks)

    for c <- round.proposals, do: await_ready(c.project)
    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
  end

  @tag spec: "agents.proposals.waits"
  test "the startup wait counts from a contender's own render, not its wait for a queue slot",
       %{project: p, picks: picks} do
    put_startup_wait(80)
    picks = picks ++ [%{backend: "claude", model: nil, effort: nil}]

    assert {:ok, round} = Proposals.start(p, "A cube", picks)
    for c <- round.proposals, do: Chat.subscribe(c.project_id)

    # Oban runs proposal_checks only when the test drains it, so every startup
    # render is still waiting for its queue slot, well past the startup wait.
    refute_receive {:agent, :running}, 200
    assert Enum.map(round.proposals, &proposal_state/1) == [:queued, :queued, :queued]

    # Draining runs one render at a time. Each fork's render lock is held, so the
    # first render has its slot and cannot finish, and the others wait behind it.
    holders = Enum.map(round.proposals, &hold_render_lock/1)
    test_pid = self()

    start_supervised!(
      {Task, fn -> send(test_pid, {:drained, Oban.drain_queue(queue: :proposal_checks)}) end},
      id: :drain
    )

    assert_receive {:agent, :running}, 15_000

    assert round.proposals |> Enum.map(&proposal_state/1) |> Enum.frequencies() ==
             %{running: 1, queued: 2}

    for holder <- holders, do: send(holder, :release)
    assert_receive {:drained, drained}, 30_000
    assert %{success: 3} = drained

    for c <- round.proposals, do: await_ready(c.project)
    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
  end

  @tag spec: "agents.proposals.waits"
  test "a startup render goes ahead of a check job already waiting for a slot",
       %{project: p, picks: picks} do
    put_startup_wait(to_timeout(minute: 1))

    # An earlier round's contender ended, and its scoring job waits for a slot.
    {scored, _other, _r} = settled_round(p, picks)
    started = %{"started_at" => DateTime.to_iso8601(DateTime.utc_now()), "changed" => ["chosen"]}

    :ok =
      Proposals.schedule_checks(
        Repo.update!(Ecto.Changeset.change(Repo.reload!(scored), metrics: started))
      )

    check = Repo.get_by!(Clay.Jobs.Record, project_id: scored.project_id, kind: "proposal_checks")

    assert {:ok, round} = Proposals.start(p, "A cube", picks)
    for c <- round.proposals, do: Chat.subscribe(c.project_id)

    # A slot frees. A startup render takes it, and the check job keeps waiting.
    assert %{success: 1} = Oban.drain_queue(queue: :proposal_checks, with_limit: 1)
    assert_enqueued(queue: :proposal_checks, args: %{id: check.id})

    :ok = Oban.cancel_job(check.oban_id)
    assert %{success: 1} = Oban.drain_queue(queue: :proposal_checks)
    for c <- round.proposals, do: await_ready(c.project)
    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
  end

  @tag spec: "agents.proposals.waits"
  test "a startup render lost before it runs does not hold its agent for good",
       %{project: p, picks: picks} do
    put_startup_wait(60)
    put_env(:proposal_startup_queue_wait_ms, 80)

    assert {:ok, round} = Proposals.start(p, "A cube", picks)
    for c <- round.proposals, do: Chat.subscribe(c.project_id)

    # Clay.Jobs loses each render's function, as when it restarts, so each job
    # ends without running it and nothing tells the agent the render is over.
    for c <- round.proposals do
      job = Repo.get_by!(Clay.Jobs.Record, project_id: c.project_id, kind: "proposal_render")
      assert is_function(Clay.Jobs.take_callback(job.id))
    end

    drained = Oban.drain_queue(queue: :proposal_checks)
    assert drained.cancelled == length(picks)

    for _ <- round.proposals, do: assert_receive({:agent, :running}, 5_000)

    for c <- round.proposals, do: await_ready(c.project)
    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
  end

  defp put_startup_wait(ms), do: put_env(:proposal_startup_wait_ms, ms)

  defp put_env(key, value) do
    old = Application.fetch_env(:clay, key)

    on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(:clay, key, previous)
        :error -> Application.delete_env(:clay, key)
      end
    end)

    Application.put_env(:clay, key, value)
  end

  defp proposal_state(contender), do: Repo.get!(Clay.Proposals.Proposal, contender.id).state

  defp hold_render_lock(contender) do
    test_pid = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           Clay.Assembly.while_idle(contender.project, fn ->
             send(test_pid, {:render_locked, contender.id})

             receive do
               :release -> :ok
             end
           end)
         end},
        id: {:render_lock, contender.id}
      )

    id = contender.id
    assert_receive {:render_locked, ^id}, 5_000
    holder
  end

  @tag spec: ["agents.proposals.waits", "agents.proposals.metrics"]
  test "an ending records an open question, and a failure names the work it kept", %{
    project: p,
    picks: picks
  } do
    assert {:ok, r} = Proposals.start(p, "A cube", picks)
    for c <- r.proposals, do: await_ready(c.project)
    [first, second] = Enum.sort_by(r.proposals, & &1.backend)

    Chat.append(first.project, :question, text: "Round or square?", options: ["Round", "Square"])
    Clay.ProposalCLI.finish(first.project, first.backend, "Which shape do you want?")
    await_idle(first.project)
    asked = Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == first.id))
    assert asked.state == :done
    assert asked.metrics["has_question"] == true

    :ok = Scene.save(second.project, %Scene{objects: [part("cube", 20)]})

    Clay.ProposalCLI.finish(
      second.project,
      second.backend,
      "Partly done.",
      "The agent turn ran out of time after 1 h."
    )

    await_idle(second.project)
    failed = Enum.find(Proposals.round(p, r.id).proposals, &(&1.id == second.id))
    assert failed.state == :failed
    assert failed.metrics["has_question"] == false

    assert failed.failure =~
             ~r/Its work is kept: \d+ changed parts? (is|are) in this proposal\.\z/

    assert Enum.map(Scene.load(second.project).objects, & &1.id) == ["cube"]
  end

  defp await_ready(project, calls \\ 1) do
    Clay.Chat.subscribe(project.id)
    if project.parent_id, do: Clay.Chat.subscribe(project.parent_id)

    try do
      wait_until(fn ->
        p = Clay.Repo.get_by(Clay.Proposals.Proposal, project_id: project.id)

        if p.state == :failed,
          do: flunk("The proposal failed before its first tool: #{p.failure}")

        Enum.count(Clay.Chat.history(project), &(&1["kind"] == "tool")) >= calls
      end)
    rescue
      error in ExUnit.AssertionError ->
        p = Clay.Repo.get_by(Clay.Proposals.Proposal, project_id: project.id)

        states =
          for {pid, _} <- Registry.lookup(Clay.AgentRegistry, project.id),
              do: :sys.get_state(pid) |> Map.take([:queue, :port, :screening, :routing, :started])

        flunk("#{Exception.message(error)}; #{inspect({p.state, p.failure, states})}")
    end
  end

  defp await_idle(project) do
    parent = Projects.get!(project.parent_id)
    Chat.subscribe(parent.id)

    wait_until(fn ->
      proposal = Clay.Repo.get_by!(Clay.Proposals.Proposal, project_id: project.id)
      proposal.state in [:done, :failed, :stopped] and not is_nil(proposal.metrics["finished_at"])
    end)
  rescue
    error in ExUnit.AssertionError ->
      proposal = Clay.Repo.get_by!(Clay.Proposals.Proposal, project_id: project.id)

      flunk(
        "#{Exception.message(error)}; #{inspect(Map.take(proposal, [:state, :metrics, :failure]))}; agent #{inspect(Agent.status(project.id))}"
      )
  end

  defp wait_until(fun) do
    if fun.() do
      :ok
    else
      receive do
        _event -> wait_until(fun)
      after
        30_000 -> flunk("The expected proposal event did not arrive")
      end
    end
  end

  @tag :openscad
  test "an unsupported conversation handoff keeps the chosen design and starts a new conversation",
       %{project: p, picks: picks} do
    :ok = Scene.save(p, %Scene{objects: [part("cube", 10)]})
    assert {:ok, round} = Proposals.start(p, "Bigger cube", picks)
    chosen = Enum.find(round.proposals, &(&1.backend == "codex"))
    for contender <- round.proposals, do: await_ready(contender.project)
    :ok = Scene.save(chosen.project, %Scene{objects: [part("cube", 20)]})

    for contender <- round.proposals do
      Clay.ProposalCLI.finish(contender.project, contender.backend)
      await_idle(contender.project)
    end

    # Antigravity has no conversation-copy protocol, even when the fork has a session.
    previous = Application.fetch_env(:clay, :antigravity_dev)
    Application.put_env(:clay, :antigravity_dev, true)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:antigravity_dev, previous}]) end)
    Projects.update(chosen.project, agent_sessions: %{"antigravity" => "previous-thread"})

    Repo.get!(Clay.Proposals.Proposal, chosen.id)
    |> Ecto.Changeset.change(backend: "antigravity")
    |> Repo.update!()

    assert {:ok, _} = Proposals.pick(p, round.id, chosen.id)
    adopted = Projects.get!(p.id)
    assert adopted.agent_backend == "antigravity"
    assert adopted.agent_sessions["antigravity"] == nil
    assert adopted.agent_pick_note =~ "Continue from the design in Main"
    assert Scene.get(Scene.load(adopted), "cube").source["size"] == [20, 10, 10]
  end

  @tag spec: ["agents.proposals.copies", "agents.proposals.waits"]
  test "start clones forks without waiting on the reel lock, skips startup views.png and tracks setup steps",
       %{project: p, picks: picks} do
    alias Clay.Studio.ReelRetention

    mesh = "solid box\nendsolid box\n"
    mask = ~s({"facets":[1]})
    mask_h = Base.encode16(:crypto.hash(:sha256, mask), case: :lower)
    mesh_h = Base.encode16(:crypto.hash(:sha256, mesh), case: :lower)

    :ok = Scene.save(p, %Scene{objects: [part("cube", 10)]})
    File.mkdir_p!(Project.path(p, "out/checks"))
    File.mkdir_p!(Project.path(p, "out/objects"))
    check_file = Project.path(p, "out/checks/#{mask_h}.json")
    File.write!(check_file, mask)
    File.write!(Project.path(p, "out/objects/cube.stl"), mesh)

    File.write!(
      Project.path(p, "out/objects/cube.json"),
      Jason.encode!(%{
        "key" => "k1",
        "portable" => "p1",
        "printability" => %{
          "render_key" => "k1",
          "issues" => [],
          "facet_mask" => %{
            "path" => Path.relative_to(check_file, p.dir),
            "h" => mask_h,
            "mesh_h" => mesh_h
          }
        }
      })
    )

    test_pid = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           ReelRetention.locked(fn ->
             send(test_pid, :reel_lock_held)

             receive do
               :release -> :ok
             end
           end)
         end},
        id: :proposal_start_reel_lock
      )

    assert_receive :reel_lock_held, 5_000
    put_startup_wait(to_timeout(minute: 1))

    # Starting the round must not block on the node-wide reel lock.
    start_task =
      Task.async(fn ->
        Proposals.start(p, "A cube", picks, [], on_step: &send(test_pid, {:setup_step, &1}))
      end)

    assert {:ok, round} = Task.await(start_task, 10_000)
    assert_received {:setup_step, :saving}
    assert_received {:setup_step, :copying}
    assert Enum.all?(round.proposals, &(&1.metrics["setup"] == "preparing"))
    assert Enum.all?(round.proposals, &(Outcome.of(&1).label == "Preparing the design"))

    send(holder, :release)

    for c <- round.proposals do
      assert File.regular?(Project.path(c.project, "out/checks/#{mask_h}.json"))
      refute File.exists?(Project.views_png(c.project))
    end

    assert %{success: 2} = Oban.drain_queue(queue: :proposal_checks)

    for c <- round.proposals do
      refute File.exists?(Project.views_png(c.project))
      await_ready(c.project)
    end

    assert :ok = Proposals.stop(p, round.id)
    for c <- round.proposals, do: await_idle(c.project)
  end
end
