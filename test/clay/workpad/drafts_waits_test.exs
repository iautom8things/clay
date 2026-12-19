defmodule Clay.Workpad.DraftsWaitsTest do
  # shared: application config draft_render_wait_ms and call trace patterns are global
  use Clay.TestCase, async: false
  @moduletag area: :history

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Scene.Object
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  setup do
    n = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "clay-waits-#{System.pid()}-#{n}")
    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)
    p = %Project{id: "waits-#{n}", dir: dir, slug: "waits", title: "Waits"}

    box =
      Object.from_map(%{
        "id" => "box",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [10, 10, 10]}
      })

    :ok = Scene.save(p, %Scene{objects: [box]})
    %{p: p}
  end

  defp ids(project), do: Enum.map(Scene.load(project).objects, & &1.id)

  defp wait(ms) do
    old = Application.fetch_env(:clay, :draft_render_wait_ms)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:clay, :draft_render_wait_ms, value)
        :error -> Application.delete_env(:clay, :draft_render_wait_ms)
      end
    end)

    Application.put_env(:clay, :draft_render_wait_ms, ms)
  end

  defp rendering(p) do
    test = self()

    blocker =
      start_supervised!(
        {Task,
         fn ->
           Assembly.while_idle(p, fn ->
             send(test, :render_locked)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :render_locked
    blocker
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "agents.proposals.waits"]
  test "a copy and an open_draft pull give up on a render and can be retried", %{p: p} do
    wait(0)
    {:ok, first} = Drafts.open(p, "First")
    blocker = rendering(p)
    ref = Process.monitor(blocker)

    assert Copy.copy(p, "main", first["id"], ["box"], []) == {:error, Copy.busy()}
    assert ids(Drafts.project(p, first)) == []

    assert Drafts.open(p, "Second", objects: ["box"]) == {:error, Copy.busy()}
    assert Enum.map(Drafts.list(p), & &1["name"]) == ["First"]

    send(blocker, :release)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}

    assert {:ok, second} = Drafts.open(p, "Second", objects: ["box"])
    assert ids(Drafts.project(p, second)) == ["box"]
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "agents.proposals.waits"]
  test "an open_draft that gives up on its own draft's render leaves no draft", %{p: p} do
    wait(0)
    # The draft's id comes from its name, so its render lock can be held first.
    blocker = rendering(Drafts.project(p, %{"id" => "second"}))
    ref = Process.monitor(blocker)

    assert Drafts.open(p, "Second", objects: ["box"]) == {:error, Copy.busy()}
    assert Drafts.list(p) == []

    send(blocker, :release)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}

    # The id stays reserved, because the render may still write into its folder.
    assert {:ok, %{"id" => "second-2"} = second} = Drafts.open(p, "Second", objects: ["box"])
    assert ids(Drafts.project(p, second)) == ["box"]
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "agents.proposals.waits"]
  test "an open_draft whose turn ended while its draft renders leaves no draft", %{p: p} do
    wait(0)
    rendering(%{p | dir: Path.join(p.dir, ".clay/drafts/second")})

    assert Drafts.open(p, "Second", objects: ["box"], turn: "ended-turn") ==
             {:error, Copy.ended()}

    assert Drafts.list(p) == []
  end

  @tag spec: "clay.drafting_areas.bounded_waits"
  test "an open_draft that fails for another reason while its draft renders says that reason",
       %{p: p} do
    wait(0)
    rendering(%{p | dir: Path.join(p.dir, ".clay/drafts/second")})
    assert {:error, "No object nope in the source."} = Copy.plan(p, ["nope"], [])

    assert Drafts.open(p, "Second", objects: ["nope"]) ==
             {:error, "No object nope in the source."}

    assert Drafts.list(p) == []
  end

  # Holds a scene's writer lock, as a slow edit would, until the test sends :release.
  defp editing(project) do
    test = self()

    blocker =
      start_supervised!(
        {Task,
         fn ->
           :global.trans({{Scene, project.dir}, self()}, fn ->
             send(test, :scene_locked)

             receive do
               :release -> :ok
             end
           end)
         end},
        id: {:editing, project.dir}
      )

    assert_receive :scene_locked
    blocker
  end

  # Runs fun in a task, so a call that never gives up fails the test instead of hanging it.
  defp answer(fun) do
    supervisor = start_supervised!(Task.Supervisor)
    task = Task.Supervisor.async_nolink(supervisor, fun)

    case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> flunk("the call was still waiting after 5 s")
    end
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "clay.drafting_areas.bounded_render_lock"]
  test "a copy that waits on a scene edit under its render locks gives up and frees them",
       %{p: p} do
    wait(0)
    {:ok, first} = Drafts.open(p, "First")
    draft = Drafts.project(p, first)
    blocker = editing(draft)
    ref = Process.monitor(blocker)

    assert answer(fn -> Copy.copy(p, "main", first["id"], ["box"], []) end) ==
             {:error, Copy.busy()}

    assert ids(draft) == []
    assert ids(p) == ["box"]
    # The edit still holds the scene, but neither render lock is left held.
    assert Assembly.while_idle(p, fn -> :free end, 0) == :free
    assert Assembly.while_idle(draft, fn -> :free end, 0) == :free

    send(blocker, :release)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}

    assert {:ok, _} = Copy.copy(p, "main", first["id"], ["box"], [])
    assert ids(draft) == ["box"]
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "clay.drafting_areas.bounded_render_lock"]
  test "a Take preview gives up on a draft render instead of holding Main's lock", %{p: p} do
    wait(0)
    {:ok, first} = Drafts.open(p, "First")
    {:ok, _} = Copy.copy(p, "main", first["id"], ["box"], [])
    draft = Drafts.project(p, first)
    rendering(draft)

    assert answer(fn -> Copy.preview_take(p, first["id"], ["box"]) end) ==
             {:error, Copy.busy()}

    # Main is free while the draft still renders.
    assert Assembly.while_idle(p, fn -> :free end, 0) == :free
  end

  @tag spec: "clay.drafting_areas.bounded_waits"
  test "a discard gives up on its draft's render and can be retried", %{p: p} do
    wait(0)
    {:ok, busy} = Drafts.open(p, "Busy")
    blocker = rendering(Drafts.project(p, busy))
    ref = Process.monitor(blocker)

    assert answer(fn -> Drafts.discard(p, busy["id"]) end) == {:error, Copy.busy()}
    assert Enum.map(Drafts.list(p), & &1["id"]) == ["busy"]

    send(blocker, :release)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}

    assert Drafts.discard(p, busy["id"]) == :ok
    assert Drafts.list(p) == []
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "clay.drafting_areas.retention"]
  test "the sweep skips an idle draft while it renders instead of waiting", %{p: p} do
    {:ok, old} = Drafts.open(p, "Old")
    draft = Drafts.project(p, old)
    out = Project.path(draft, "out")
    File.mkdir_p!(out)
    File.write!(Path.join(out, "scene.json"), "{}")
    # Two days idle, so the sweep drops its render output once nothing renders it.
    for file <- [Project.path(draft, "scene.json"), Path.join(out, "scene.json")],
        do: File.touch!(file, System.os_time(:second) - 2 * 86_400)

    blocker = rendering(draft)
    ref = Process.monitor(blocker)

    assert {:ok, %{"id" => "new"}} = answer(fn -> Drafts.open(p, "New") end)
    assert File.regular?(Path.join(out, "scene.json"))

    send(blocker, :release)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}

    assert Drafts.sweep(p) == :ok
    refute File.exists?(out)
  end

  @tag spec: ["clay.drafting_areas.bounded_waits", "agents.proposals.waits"]
  test "a call whose turn is over writes nothing", %{p: p} do
    {:ok, draft} = Drafts.open(p, "Late")

    assert Copy.copy(p, "main", draft["id"], ["box"], turn: "ended-turn") ==
             {:error, Copy.ended()}

    assert ids(Drafts.project(p, draft)) == []
    assert Drafts.open(p, "Later", objects: ["box"], turn: "ended-turn") == {:error, Copy.ended()}
    assert Enum.map(Drafts.list(p), & &1["name"]) == ["Late"]

    {:ok, _} = Registry.register(Clay.AgentRegistry, {:agent_calls, p.id}, "live-turn")
    assert Clay.Agent.turn(p.id) == "live-turn"
    assert {:ok, _} = Copy.copy(p, "main", draft["id"], ["box"], turn: "live-turn")
    assert ids(Drafts.project(p, draft)) == ["box"]
  end

  @tag spec: "clay.drafting_areas.render_stays_inside"
  test "a look waiting for a render reads and writes nothing through a link made meanwhile",
       %{p: p} do
    # Render output outside the project: a manifest, a mesh and old looks.
    outside = p.dir <> "-outside"
    on_exit(fn -> File.rm_rf(outside) end)
    File.mkdir_p!(Path.join(outside, "objects"))
    File.mkdir_p!(Path.join(outside, "looks"))
    File.write!(Path.join(outside, "objects/box.stl"), "solid box\nendsolid box\n")
    box = %{"id" => "box", "bbox" => %{"min" => [0, 0, 0], "max" => [10, 10, 10]}}
    File.write!(Path.join(outside, "scene.json"), Jason.encode!(%{"objects" => [box]}))
    for n <- 1..45, do: File.write!(Path.join(outside, "looks/#{n}.png"), "old")
    files = Path.wildcard(Path.join(outside, "**"), match_dot: true)
    blocker = rendering(p)
    # Nothing is rendered yet, so the look renders first and waits for the lock.
    task = traced(fn -> Assembly.look(p) end, :render, [:local])
    pid = task.pid
    dir = p.dir

    assert_receive {:trace, ^pid, :call, {Assembly, :render, [%{dir: ^dir} | _]}}
    File.ln_s!(outside, Project.path(p, "out"))
    send(blocker, :release)

    assert {:error, "A folder Clay writes to under .clay is a symlink" <> _} = Task.await(task)
    assert Path.wildcard(Path.join(outside, "**"), match_dot: true) == files
  end

  describe "a .clay/drafts swapped for a link while a call waits for a render" do
    setup %{p: p} do
      outside = p.dir <> "-outside"
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf(outside) end)
      %{outside: outside, drafts: Path.join(p.dir, ".clay/drafts")}
    end

    # Runs fun in a task that tells the test when it calls Assembly's `name`,
    # by default when it asks for a render lock. [:local] also catches calls
    # from inside Assembly.
    defp traced(fun, name \\ :while_idle, flags \\ []) do
      :erlang.trace_pattern({Assembly, name, :_}, true, flags)
      on_exit(fn -> :erlang.trace_pattern({Assembly, name, :_}, false, flags) end)
      supervisor = start_supervised!(Task.Supervisor)

      task =
        Task.Supervisor.async(supervisor, fn ->
          receive do
            :go -> fun.()
          end
        end)

      :erlang.trace(task.pid, true, [:call])
      send(task.pid, :go)
      task
    end

    defp swap(drafts, outside) do
      File.rename!(drafts, drafts <> "-aside")
      File.ln_s!(outside, drafts)
    end

    defp plant(dir, rel) do
      file = Path.join([dir, rel, "keep"])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "outside")
      file
    end

    @tag spec: "clay.drafting_areas.no_symlinks"
    test "a failed open_draft's cleanup under the lock touches nothing outside", ctx do
      %{p: p, outside: outside, drafts: drafts} = ctx
      wait(60_000)
      keep = plant(outside, "second")
      dir = Path.join(drafts, "second")
      blocker = rendering(%{p | dir: dir})
      task = traced(fn -> Drafts.open(p, "Second", objects: ["nope"]) end)
      pid = task.pid

      assert_receive {:trace, ^pid, :call, {Assembly, :while_idle, [%{dir: ^dir} | _]}}
      swap(drafts, outside)
      send(blocker, :release)

      assert Task.await(task) ==
               {:error, "Draft files must stay inside the project, without symlinks."}

      assert File.read!(keep) == "outside"
      assert File.ls!(Path.join(outside, "second")) == ["keep"]
    end

    @tag spec: "clay.drafting_areas.no_symlinks"
    test "a failed open_draft that gives up on its draft's render deletes nothing outside",
         ctx do
      %{p: p, outside: outside, drafts: drafts} = ctx
      # The open gives up on the render after three seconds, room for the swap
      # even on a loaded machine.
      wait(3_000)
      keep = plant(outside, "second")
      dir = Path.join(drafts, "second")
      rendering(%{p | dir: dir})
      task = traced(fn -> Drafts.open(p, "Second", objects: ["nope"]) end)
      pid = task.pid

      assert_receive {:trace, ^pid, :call, {Assembly, :while_idle, [%{dir: ^dir} | _]}}
      swap(drafts, outside)

      assert Task.await(task) ==
               {:error, "Draft files must stay inside the project, without symlinks."}

      assert File.read!(keep) == "outside"
      assert File.ls!(outside) == ["second"]
    end

    @tag spec: "clay.drafting_areas.render_stays_inside"
    test "a draft render waiting for its lock writes and deletes nothing outside", ctx do
      %{p: p, outside: outside, drafts: drafts} = ctx
      {:ok, meta} = Drafts.open(p, "Second")
      draft = Drafts.project(p, meta)
      # A folder outside that looks like the draft, render output and all.
      File.cp_r!(draft.dir, Path.join(outside, "second"))
      keep = plant(outside, "second/.clay/out/adopt")
      stale = plant(outside, "second/.clay/out/objects")
      blocker = rendering(draft)
      task = traced(fn -> Assembly.render(draft, views: false, broadcast: false) end, :render)
      pid = task.pid
      dir = draft.dir

      # The blocker holds the lock, so the render waits until the release below.
      assert_receive {:trace, ^pid, :call, {Assembly, :render, [%{dir: ^dir} | _]}}
      swap(drafts, outside)
      send(blocker, :release)

      assert {:error, %{"scene" => "A folder Clay writes to under .clay is a symlink" <> _}} =
               Task.await(task)

      assert File.read!(keep) == "outside"
      assert File.read!(stale) == "outside"
      refute File.exists?(Path.join(outside, "second/.clay/out/scene.json"))
    end

    # Links the draft's path to `outside` as soon as the folder there is gone,
    # as an agent's loop would, until the test says stop.
    defp link_when_gone(dir, outside) do
      receive do
        :stop -> :ok
      after
        0 ->
          case File.ln_s(outside, dir) do
            :ok -> :ok
            {:error, _} -> link_when_gone(dir, outside)
          end
      end
    end

    @tag spec: "clay.drafting_areas.no_symlinks"
    test "a failed open_draft empties its draft without writing through a link made meanwhile",
         ctx do
      %{p: p, outside: outside, drafts: drafts} = ctx
      wait(60_000)
      scene = Path.join(outside, ".clay/scene.json")
      File.mkdir_p!(Path.dirname(scene))
      File.write!(scene, "outside")
      dir = Path.join(drafts, "second")
      blocker = rendering(%{p | dir: dir})
      task = traced(fn -> Drafts.open(p, "Second", objects: ["nope"]) end)
      pid = task.pid

      # The open failed and waits for the draft's lock to empty it.
      assert_receive {:trace, ^pid, :call, {Assembly, :while_idle, [%{dir: ^dir} | _]}}

      linkers =
        for n <- 1..4,
            do: start_supervised!({Task, fn -> link_when_gone(dir, outside) end}, id: {:link, n})

      send(blocker, :release)
      result = Task.await(task)

      for linker <- linkers do
        ref = Process.monitor(linker)
        send(linker, :stop)
        assert_receive {:DOWN, ^ref, :process, ^linker, _}
      end

      assert match?({:ok, %{"id" => "second"}}, result) or
               result == {:error, "Draft files must stay inside the project, without symlinks."}

      assert File.read!(scene) == "outside"
      assert File.ls!(outside) == [".clay"]
      assert File.ls!(Path.dirname(scene)) == ["scene.json"]
    end

    @tag spec: "clay.drafting_areas.no_symlinks"
    test "a discard waiting on a render deletes nothing outside", ctx do
      %{p: p, outside: outside, drafts: drafts} = ctx
      {:ok, gone} = Drafts.open(p, "Gone")
      draft = Drafts.project(p, gone)
      dir = draft.dir
      keep = plant(outside, "gone")
      blocker = rendering(draft)
      task = traced(fn -> Drafts.discard(p, "gone") end)
      pid = task.pid

      assert_receive {:trace, ^pid, :call, {Assembly, :while_idle, [%{dir: ^dir} | _]}}
      swap(drafts, outside)
      send(blocker, :release)

      assert {:error, "No open draft \"gone\"" <> _} = Task.await(task)
      assert File.read!(keep) == "outside"
      assert File.ls!(outside) == ["gone"]
    end
  end
end
