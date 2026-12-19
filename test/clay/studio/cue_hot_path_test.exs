defmodule Clay.Studio.CueHotPathTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  import ExUnit.CaptureLog
  alias Clay.Accounts.Scope
  alias Clay.{Assembly, Projects, Workpad}
  alias Clay.Studio.{Cues, Reel, ReelRetention, ReelWriter}

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    actor = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(actor, "Hot path")
    %{actor: actor, project: project}
  end

  defp attrs(changes) do
    Map.merge(
      %{
        turn_id: "live",
        feed_id: "main",
        generation: 1,
        kind: :tool_completed,
        targets: [],
        result: %{}
      },
      changes
    )
  end

  # Retention deletes a check file nothing references, so the file's survival
  # shows that no sweep ran.
  defp orphan_check(project) do
    file = Path.join(project.dir, ".clay/out/checks/orphan.json")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "{}")
    file
  end

  # Counts this workspace's sweeps. A sweep reports in the process that runs
  # it, so once the writer has synced, every sweep it ran is in the mailbox.
  defp count_sweeps do
    test = self()
    workspace = Projects.workspace()
    handler = "reel-sweeps-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :studio, :reel_sweep],
      fn _, _, metadata, _ ->
        if metadata.workspace == workspace, do: send(test, :reel_swept)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    fn -> swept(0) end
  end

  defp swept(count) do
    receive do
      :reel_swept -> swept(count + 1)
    after
      0 -> count
    end
  end

  # Sweeps the workspace and answers what that sweep walked and read.
  defp sweep_walk do
    test = self()
    handler = "reel-walk-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :studio, :reel_sweep],
      fn _, measurements, _, _ -> if self() == test, do: send(test, {:walk, measurements}) end,
      nil
    )

    try do
      assert {:ok, _} = ReelRetention.sweep()
      assert_received {:walk, %{walked: walked, read: read}}
      %{walked: walked, read: read}
    after
      :telemetry.detach(handler)
    end
  end

  defp mesh(project) do
    file = Assembly.stl_path(project, "lid")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "lid mesh")
    %{"h" => h} = Assembly.Stl.publish(file, %{})
    immutable = Assembly.Stl.asset(file, h)
    %{"id" => "lid", "url" => Clay.Project.url(project, immutable), "h" => h, "matrix" => [1]}
  end

  @tag spec: ["clay.studio_reel.budget", "clay.studio_reel.record"]
  test "cues in a workspace full of reel turns record in order without a sweep each", ctx do
    sweeps = count_sweeps()
    writer = start_supervised!({ReelWriter, name: nil})
    server = start_supervised!({Cues, name: nil, reel_opts: [writer: writer]})
    publish = &Cues.publish(ctx.actor, ctx.project.id, attrs(&1), server)

    for n <- 1..12 do
      assert {:ok, _} = publish.(%{turn_id: "old-#{n}", kind: :turn_completed})
    end

    assert {:ok, %{seq: 1}} = publish.(%{})
    for seq <- 2..60, do: assert({:ok, %{seq: ^seq}} = publish.(%{}))
    :ok = ReelWriter.sync(writer)

    # The workspace's first cue sweeps. The other turns and cues fall inside
    # the interval.
    assert sweeps.() == 1
    assert {:ok, %{cues: rows, through_seq: 60}} = Reel.turn(ctx.project, "live", 30)
    assert Enum.map(rows, & &1["seq"]) == Enum.to_list(31..60)
    assert length(ReelRetention.entries(ctx.project)) == 13
  end

  @tag spec: ["clay.studio_reel.budget", "clay.studio_reel.record"]
  test "a new turn inside the interval keeps the turn limit without a sweep", ctx do
    sweeps = count_sweeps()
    writer = start_supervised!({ReelWriter, name: nil})
    server = start_supervised!({Cues, name: nil, reel_opts: [writer: writer, max_turns: 3]})
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, "live")
    publish = &Cues.publish(ctx.actor, ctx.project.id, attrs(&1), server)
    row = mesh(ctx.project)

    assert {:ok, %{seq: 1}} = publish.(%{kind: :part_completed, targets: ["lid"], result: row})

    for n <- 1..5 do
      assert {:ok, _} = publish.(%{turn_id: "old-#{n}", kind: :turn_completed})
      :ok = ReelWriter.sync(writer)
      assert length(ReelRetention.entries(ctx.project)) == min(n + 1, 3)
    end

    assert sweeps.() == 1
    # The least recently used closed turns made room. The live turn and its
    # frame stay.
    assert {:ok, %{turns: turns}} = Reel.index(ctx.project)
    assert turns |> Enum.map(& &1["turn_id"]) |> Enum.sort() == ["live", "old-4", "old-5"]
    assert {:ok, %{"objects" => [%{"available" => true}]}} = Reel.frame(ctx.project, "live", 1)
  end

  @tag spec: "clay.studio_reel.budget"
  test "a long turn sweeps again once the interval has passed, not before", ctx do
    sweeps = count_sweeps()
    clock = :counters.new(1, [])
    writer = start_supervised!({ReelWriter, name: nil})
    opts = [writer: writer, sweep_every: 1_000, now: fn -> :counters.get(clock, 1) end]
    server = start_supervised!({Cues, name: nil, reel_opts: opts})

    cue_at = fn ms, turn ->
      :counters.put(clock, 1, ms)
      assert {:ok, _} = Cues.publish(ctx.actor, ctx.project.id, attrs(%{turn_id: turn}), server)
      :ok = ReelWriter.sync(writer)
      sweeps.()
    end

    assert cue_at.(0, "live") == 1
    orphan = orphan_check(ctx.project)

    # Neither a cue nor a new turn inside the interval restarts it.
    assert cue_at.(500, "live") == 0
    assert cue_at.(999, "next") == 0
    assert File.exists?(orphan)

    assert cue_at.(1_000, "live") == 1
    refute File.exists?(orphan)
    assert cue_at.(1_999, "third") == 0
    assert cue_at.(2_000, "third") == 1
  end

  @tag spec: ["clay.studio_reel.budget", "clay.studio_reel.scenario.draft_checks"]
  test "stored checks share the sweep interval and keep their pins", ctx do
    sweeps = count_sweeps()
    clock = :counters.new(1, [])
    opts = [sweep_every: 1_000, now: fn -> :counters.get(clock, 1) end]
    store = &ReelRetention.store_check(ctx.project, "check #{&1}", ".stl", opts)

    files =
      for n <- 1..5 do
        assert {:ok, file, _} = store.(n)
        file
      end

    assert sweeps.() == 1
    orphan = orphan_check(ctx.project)
    pins = Path.wildcard(Path.join(ctx.project.dir, ".clay/out/checks/*.pin-*"))
    assert length(pins) == 5

    :counters.put(clock, 1, 1_000)
    assert {:ok, last, _} = store.(6)
    assert sweeps.() == 1
    refute File.exists?(orphan)
    assert Enum.all?([last | files] ++ pins, &File.exists?/1)

    # Released checks nothing references go at the next sweep.
    for file <- [last | files], do: ReelRetention.release_pin(file)
    assert {:ok, %{bytes: 0}} = ReelRetention.sweep()
  end

  @tag spec: "clay.studio_reel.budget"
  test "a check that would pass the budget the last sweep measured sweeps at once", ctx do
    sweeps = count_sweeps()
    opts = [max_bytes: 1_000]
    held = String.duplicate("a", 600)

    assert {:ok, file, _} = ReelRetention.store_check(ctx.project, held, ".stl", opts)
    assert sweeps.() == 1
    assert {:ok, _, _} = ReelRetention.store_check(ctx.project, "small", ".stl", opts)
    assert sweeps.() == 0

    # The pinned check holds the budget, so admission refuses inside the interval.
    assert {:error, :busy} =
             ReelRetention.store_check(ctx.project, String.duplicate("b", 600), ".stl", opts)

    assert sweeps.() == 1
    assert File.read!(file) == held
  end

  @tag spec: "clay.studio_reel.budget"
  test "a slow sweep rests nine times as long as it ran, counted from its end" do
    reads = :counters.new(1, [])
    # The sweep starts at one second and ends at two, however often it reads the clock.
    clock = fn ->
      :counters.add(reads, 1, 1)
      if :counters.get(reads, 1) == 1, do: 1_000, else: 2_000
    end

    assert {:ok, _} = ReelRetention.sweep(now: clock)
    refute ReelRetention.sweep_due?(sweep_every: 1_000, now: fn -> 10_999 end)
    assert ReelRetention.sweep_due?(sweep_every: 1_000, now: fn -> 11_000 end)

    assert {:ok, _} = ReelRetention.sweep(now: fn -> 20_000 end)
    refute ReelRetention.sweep_due?(sweep_every: 1_000, now: fn -> 20_999 end)
    assert ReelRetention.sweep_due?(sweep_every: 1_000, now: fn -> 21_000 end)
  end

  @tag spec: "clay.studio_reel.budget"
  test "a sweep walks turns that recorded since and reads reports only where checks live",
       ctx do
    writer = start_supervised!({ReelWriter, name: nil})
    server = start_supervised!({Cues, name: nil, reel_opts: [writer: writer]})
    publish = &Cues.publish(ctx.actor, ctx.project.id, attrs(&1), server)
    for turn <- ["one", "two"], do: assert({:ok, _} = publish.(%{turn_id: turn}))
    :ok = ReelWriter.sync(writer)

    assert sweep_walk() == %{walked: 2, read: 0}
    assert sweep_walk() == %{walked: 0, read: 0}
    assert {:ok, _} = publish.(%{turn_id: "two"})
    :ok = ReelWriter.sync(writer)
    assert sweep_walk() == %{walked: 1, read: 0}

    # A folder with reports and a printability folder but no sidecars is not read.
    {:ok, other} = Projects.create(ctx.actor, "No checks")
    report = Path.join(other.dir, ".clay/out/objects/base.json")
    File.mkdir_p!(Path.dirname(report))
    File.write!(report, "{}")
    File.mkdir_p!(Path.join(other.dir, ".clay/out/printability/base"))
    assert {:ok, file, _} = ReelRetention.store_check(ctx.project, "collision mesh", ".stl")
    assert sweep_walk() == %{walked: 0, read: 1}
    assert File.exists?(file)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "cues are admitted while the retention lock is held", ctx do
    writer = start_supervised!({ReelWriter, name: nil})
    server = start_supervised!({Cues, name: nil, reel_opts: [writer: writer]})
    test = self()

    # The lock belongs to the process that takes it, so another one holds it.
    holder =
      start_supervised!(
        {Task,
         fn ->
           ReelRetention.locked(fn ->
             send(test, :held)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :held

    for seq <- 1..20 do
      assert {:ok, %{seq: ^seq}} = Cues.publish(ctx.actor, ctx.project.id, attrs(%{}), server)
    end

    send(holder, :release)
    :ok = ReelWriter.sync(writer)
    assert {:ok, %{through_seq: 20}} = Reel.turn(ctx.project, "live")
  end

  @tag spec: "clay.studio_cues.per_object"
  test "a publish that reaches a busy server after its deadline is refused", ctx do
    writer = start_supervised!({ReelWriter, name: nil})
    server = start_supervised!({Cues, name: nil, reel_opts: [writer: writer]})
    :ok = :sys.suspend(server)

    assert {:error, :timeout} =
             Cues.publish(ctx.actor, ctx.project.id, attrs(%{}), server, 50)

    :ok = :sys.resume(server)

    # Messages from one process arrive in order, so the server reaches the
    # abandoned publish first. It refuses it, and this one opens the turn.
    assert {:ok, %{seq: 1}} = Cues.publish(ctx.actor, ctx.project.id, attrs(%{}), server)
    :ok = ReelWriter.sync(writer)
    assert {:ok, %{cues: [%{"seq" => 1}], through_seq: 1}} = Reel.turn(ctx.project, "live")
  end

  @tag spec: "clay.studio_cues.per_object"
  test "a publish to a stopped server answers with an error, not an exit", ctx do
    server = start_supervised!({Cues, name: nil})
    :ok = stop_supervised!(Cues)
    assert {:error, :unavailable} = Cues.publish(ctx.actor, ctx.project.id, attrs(%{}), server)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "an async publisher does not wait for a busy server and keeps its order", ctx do
    writer = start_supervised!({ReelWriter, name: nil})
    server = start_supervised!({Cues, name: nil, reel_opts: [writer: writer]})
    :ok = :sys.suspend(server)

    for kind <- [:tool_started, :tool_completed] do
      assert :ok = Cues.publish_async(ctx.actor, ctx.project.id, attrs(%{kind: kind}), server)
    end

    :ok = :sys.resume(server)
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
    assert_receive {:studio_cues, ^ref, %{cues: cues}}, 2000
    assert Enum.map(cues, &{&1.seq, &1.kind}) == [{1, :tool_started}, {2, :tool_completed}]
    :ok = ReelWriter.sync(writer)
  end

  @tag spec: "clay.studio_cues.per_object"
  test "a refused cue after a completed copy is logged and the tool keeps its result", ctx do
    turn = Ecto.UUID.generate()
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, ctx.project.id}, turn)
    context = Workpad.studio_context(ctx.project)

    # The feed moved to a newer generation after the tool read its own.
    ahead = attrs(%{turn_id: turn, generation: context.generation + 5, kind: :render_started})
    assert {:ok, _} = Cues.publish(ctx.actor, ctx.project.id, ahead)

    log =
      capture_log(fn ->
        assert %{turn_id: ^turn} =
                 Workpad.studio_tool(
                   ctx.project,
                   "copy_objects",
                   %{"from" => "draft-1", "to" => "main", "objects" => ["lid"]},
                   :end,
                   %{isError: false, content: []}
                 )
      end)

    # The test logger redacts message text. One warning each for the tool row
    # and the copy row.
    assert length(Regex.scan(~r/\[warning\]/, log)) == 2
    # The global writer records the admitted cue before the folder goes.
    :ok = ReelWriter.settle()
  end
end
