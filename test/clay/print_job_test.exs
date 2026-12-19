defmodule Clay.Export.PrintJobTest do
  # shared: application config bambu_cli is global
  use Clay.DataCase, async: false
  @moduletag area: :print
  alias Clay.{Chat, Export, Jobs, Plates, Project, Scene}
  alias Clay.Export.PrintJob
  alias Clay.MCP.Tools.Export, as: Tools

  @moduletag :openscad
  @moduletag timeout: to_timeout(minute: 3)

  setup do
    old_cli = Export.cli()
    Application.put_env(:clay, :bambu_cli, nil)
    dir = Path.join(System.tmp_dir!(), "clay-print-job-#{Ecto.UUID.generate()}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "main.scad"), "cube([20, 15, 5]);")
    project = %Project{slug: "print_job", dir: dir, title: "Print job", main: "main.scad"}

    Scene.save(project, %Scene{
      objects: [
        Clay.Scene.Object.from_map(%{
          "id" => "box",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "main.scad"},
          "print" => %{"rotate" => [0, 0, 0]}
        })
      ]
    })

    Chat.subscribe(Project.key(project))

    on_exit(fn ->
      Application.put_env(:clay, :bambu_cli, old_cli)
      Clay.History.settle()
      File.rm_rf!(dir)
    end)

    %{project: project, cli: old_cli}
  end

  @tag spec: "clay.print_flow.chain"
  test "MCP's identical normalized plates join the running app job without rendering again", %{
    project: project
  } do
    owner = self()
    assert :ok = Plates.put_custom(project, "x1c", [[%{"id" => "box", "at" => [50, 80]}]])
    assert_receive {:plates, :changed}
    original = File.read!(Plates.custom_path(project))
    id = Export.start(project, slice: false, printer: "x1c", barrier: hold(owner))
    drain = drain()
    assert_receive {:staged, worker}, to_timeout(second: 30)
    assert_receive {:rendering, :started}
    assert PrintJob.start(project, slice: false, printer: "x1c") == id

    assert [%{id: ^id, kind: "export", status: :running, stage: stage}] =
             Jobs.list(Project.key(project))

    assert stage != "starting"

    coordinator = Process.whereis(PrintJob)
    :erlang.trace(coordinator, true, [:receive])
    on_exit(fn -> :erlang.trace(coordinator, false, [:receive]) end)

    tool =
      start_supervised!(
        {Task,
         fn ->
           args = %{
             "slice" => false,
             "printer" => "x1c",
             "plates" => [[%{"id" => "box", "at" => [50.004, 80.0], "turn_z" => 360}]]
           }

           send(owner, {:tool, Tools.run("export_print", args, project)})
         end},
        id: :tool
      )

    tool_ref = Process.monitor(tool)
    # Wait until the real MCP caller has started awaiting its job before releasing the app.
    assert_receive {:trace, ^coordinator, :receive,
                    {:"$gen_call", {^tool, _}, {:await, tool_id}}},
                   to_timeout(second: 30)

    assert tool_id == id
    assert [%{id: ^id, status: :running}] = Jobs.list(Project.key(project))
    assert File.read!(Plates.custom_path(project)) == original
    refute_receive {:plates, :changed}
    send(worker, :publish)
    assert_receive {:drained, %{success: 1}}, to_timeout(second: 30)
    assert_receive {:tool, %{isError: false}}, to_timeout(second: 30)
    assert_receive {:DOWN, ^tool_ref, :process, ^tool, :normal}
    assert {:ok, %{"job_id" => ^id} = report} = PrintJob.await(id)
    assert report["scope"] == "full"
    assert Export.last(project)["export_id"] == report["export_id"]
    assert [%{id: ^id, status: :done}] = Jobs.list(Project.key(project))
    refute_receive {:rendering, :started}
    await_task(drain)
  end

  @tag spec: ["clay.print_flow.chain", "clay.print_flow.cancel"]
  test "plate edits cancel staged and queued exports and only the latest explicit request publishes",
       %{project: project} do
    owner = self()
    first = Export.start(project, slice: false, barrier: hold(owner))
    drain = drain()
    assert_receive {:staged, _}, to_timeout(second: 30)

    for x <- [50, 60, 70] do
      assert :ok = Plates.put_custom(project, "x1c", [[%{"id" => "box", "at" => [x, 80]}]])
      id = Export.start(project, slice: false)
      send(owner, {:requested, id})
    end

    assert_receive {:requested, second}
    assert_receive {:requested, third}
    assert_receive {:requested, latest}
    assert {:error, message} = PrintJob.await(first)
    assert message =~ "cancelled"
    assert {:error, "Print job cancelled. Retry the requested scope."} = PrintJob.await(second)
    assert {:error, "Print job cancelled. Retry the requested scope."} = PrintJob.await(third)
    assert_receive {:drained, _}, to_timeout(second: 60)
    await_task(drain)
    # A queue drain can finish between requests; admit any remaining latest entry.
    Oban.drain_queue(queue: :exports)
    assert {:ok, report} = PrintJob.await(latest)
    assert [%{"objects" => [%{"at" => [70.0, 80.0]}]}] = report["plates"]
    assert Export.last(project)["export_id"] == report["export_id"]
    assert [report["export_id"]] == package_ids(project)
    refute File.exists?(Path.join(Export.dir(project), ".tmp-#{report["export_id"]}"))
    assert Path.wildcard(Path.join(Export.dir(project), ".tmp-*")) == []

    # A hand edit relays out through the ordinary plate planner without slicing.
    assert :ok = Plates.put_custom(project, "x1c", [[%{"id" => "box", "at" => [90, 80]}]])
    assert {:ok, layout} = Plates.run(project)
    assert layout["input_hash"] == Plates.input_hash(project, "x1c")
    assert Export.last(project)["stale"]
    assert [report["export_id"]] == package_ids(project)
  end

  @tag spec: "clay.print_flow.cancel"
  test "cancel waits for a command's TERM-resistant descendant and refuses a foreign parent", %{
    project: project
  } do
    owner = self()
    script = Path.join(project.dir, "descendants.py")

    File.write!(script, """
    import os, signal, subprocess, sys
    child = subprocess.Popen([sys.executable, '-c', 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(120)'])
    print(child.pid, flush=True)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child.wait()
    """)

    progress = fn
      "writing the hardware list", _ ->
        port = Clay.Process.open("python3", [script], line: 1024)

        receive do
          {^port, {:data, {:eol, pid}}} -> send(owner, {:descendant, String.to_integer(pid)})
        end

        receive do
          :never -> :ok
        end

      _, _ ->
        :ok
    end

    id = Export.start(project, slice: false, on_progress: progress)
    drain = drain()
    assert_receive {:descendant, pid}, to_timeout(second: 30)
    foreign = %{project | id: Ecto.UUID.generate()}
    assert {:error, :unknown} = PrintJob.cancel(foreign, id)
    assert :ok = PrintJob.cancel(project, id)
    assert :ok = Clay.Process.await_exit([pid], to_timeout(second: 3))
    assert_receive {:drained, %{cancelled: 1}}, to_timeout(second: 15)
    assert {:error, "Print job cancelled. Retry the requested scope."} = PrintJob.await(id)
    assert Export.last(project) == nil
    assert package_ids(project) == []
    assert Path.wildcard(Path.join(Export.dir(project), ".tmp-*")) == []
    await_task(drain)
  end

  @tag spec: "clay.print_flow.cancel"
  test "a lost coordinator cannot publish late and reload refuses its job without choosing latest full",
       %{project: project} do
    assert {:ok, full} = Export.run(project, slice: false)
    id = Export.start(project, slice: false, barrier: hold(self()))
    drain = drain()
    assert_receive {:staged, worker}, to_timeout(second: 30)
    worker_ref = Process.monitor(worker)
    assert :ok = Supervisor.terminate_child(Clay.Supervisor, PrintJob)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, to_timeout(second: 15)
    assert {:ok, _} = Supervisor.restart_child(Clay.Supervisor, PrintJob)
    assert {:error, message} = PrintJob.await(id)
    assert message =~ "interrupted"
    assert Export.last(project)["export_id"] == full["export_id"]
    assert [full["export_id"]] == package_ids(project)
    assert_receive {:drained, _}, to_timeout(second: 15)
    await_task(drain)
  end

  @tag spec: "clay.print_flow.cancel"
  test "losing the durable executor cancels its staged print task", %{project: project} do
    id = Export.start(project, slice: false, barrier: hold(self()))
    {executor, executor_ref} = drain()
    assert_receive {:staged, pipeline}, to_timeout(second: 30)
    pipeline_ref = Process.monitor(pipeline)
    Process.exit(executor, :kill)
    assert_receive {:DOWN, ^executor_ref, :process, ^executor, :killed}
    assert_receive {:DOWN, ^pipeline_ref, :process, ^pipeline, :killed}
    assert {:error, "Print job cancelled. Retry the requested scope."} = PrintJob.await(id)
    assert Export.last(project) == nil
    assert package_ids(project) == []
  end

  @tag spec: "clay.print_flow.cancel"
  test "a lost durable callback interrupts a shared waiter instead of replaying or hanging", %{
    project: project
  } do
    id = Export.start(project, slice: false)
    assert is_function(Jobs.take_callback(id), 1)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :exports)
    assert {:error, message} = PrintJob.await(id)
    assert message =~ "cancelled"
    assert Export.last(project) == nil
  end

  @tag spec: "clay.print_flow.chain"
  test "hashing runs off the caller and same-size edits invalidate cached digests", %{
    project: project
  } do
    before_hash = Export.input_hash(project)
    File.write!(Path.join(project.dir, ".clay/plates.json"), "aaaa")
    middle_hash = Export.input_hash(project)
    File.write!(Path.join(project.dir, ".clay/plates.json"), "bbbb")
    after_hash = Export.input_hash(project)
    assert before_hash != middle_hash
    assert middle_hash != after_hash
    refute Enum.any?(Process.get_keys(), &match?({Clay.Export, _, _}, &1))
  end

  @tag spec: ["clay.print_export.package_identity", "clay.connector_printing.immutable_export"]
  test "a missing preset retains verified STL recovery without changing latest-full", %{
    project: project
  } do
    assert {:ok, full} = Export.run(project, slice: false)
    Application.put_env(:clay, :bambu_cli, "/missing/BambuStudio")
    assert {:error, message} = Export.run(project, slice: false)
    assert message =~ "Operational error:"
    assert message =~ "STL recovery (original orientation)"
    recovery_id = hd(package_ids(project) -- [full["export_id"]])
    assert {:ok, recovery} = Export.get(project, recovery_id)
    assert recovery["scope"] == "full"
    assert recovery["file"] == nil
    assert {:error, open_message} = Export.open_report(project, recovery_id)
    assert open_message =~ "STL recovery only"
    assert {:ok, bytes} = Export.package_file(project, recovery_id, "recovery/box.stl")
    assert bytes == File.read!(Clay.Assembly.stl_path(project, "box"))
    path = Path.join(project.dir, recovery["recovery"]["box"])
    assert Export.last(project)["export_id"] == full["export_id"]
    File.write!(path, "changed")
    assert {:error, :changed} = Export.package_file(project, recovery_id, "recovery/box.stl")
  end

  @tag spec: "clay.print_flow.cancel"
  @tag :real_slice
  unless Export.cli() && File.regular?(Export.cli()),
    do: @tag(skip: "Bambu Studio isn't installed")

  @tag :integration
  test "real Bambu slice cancels its process group and an explicit retry slices successfully", %{
    project: project,
    cli: cli
  } do
    assert is_binary(cli) and File.regular?(cli),
           "real Bambu CLI is required for C2's operator check"

    fifo = Path.join(project.dir, "slicing.fifo")
    assert {_, 0} = System.cmd("mkfifo", [fifo])
    wrapper = Path.join(project.dir, "bambu")

    File.write!(wrapper, """
    #!/usr/bin/env python3
    import pathlib, subprocess, sys
    child = subprocess.Popen([#{inspect(cli)}] + sys.argv[1:])
    marker = pathlib.Path(#{inspect(fifo <> ".sent")})
    if '--slice' in sys.argv and not marker.exists():
        marker.touch()
        with open(#{inspect(fifo)}, 'w') as ready:
            ready.write(str(child.pid) + '\\n')
    sys.exit(child.wait())
    """)

    File.chmod!(wrapper, 0o755)
    Application.put_env(:clay, :bambu_cli, wrapper)
    watcher = Clay.Process.open("cat", [fifo], line: 1024, timeout: to_timeout(second: 60))
    id = Export.start(project)
    drain = drain()
    assert_receive {^watcher, {:data, {:eol, pid_text}}}, to_timeout(second: 60)
    pid = String.to_integer(pid_text)
    Clay.Process.stop(watcher)
    assert :ok = PrintJob.cancel(project, id)
    assert :ok = Clay.Process.await_exit([pid], to_timeout(second: 3))
    assert {:error, "Print job cancelled. Retry the requested scope."} = PrintJob.await(id)
    assert package_ids(project) == []
    assert_receive {:drained, _}, to_timeout(second: 15)
    await_task(drain)

    retry = Export.start(project)
    assert retry != id
    assert %{success: 1} = Oban.drain_queue(queue: :exports)
    assert {:ok, report} = PrintJob.await(retry)
    assert report["sliced"], inspect(report["issues"])
    assert report["job_id"] == retry
    assert [report["export_id"]] == package_ids(project)
    assert {:ok, _} = Export.package_file(project, report["export_id"], "print_job.3mf")
  end

  defp hold(owner) do
    fn
      :staged ->
        send(owner, {:staged, self()})

        receive do
          :publish -> :ok
        end

      _ ->
        :ok
    end
  end

  defp drain do
    owner = self()

    pid =
      start_supervised!(
        {Task, fn -> send(owner, {:drained, Oban.drain_queue(queue: :exports)}) end}
      )

    {pid, Process.monitor(pid)}
  end

  defp await_task({pid, ref}),
    do: assert_receive({:DOWN, ^ref, :process, ^pid, :normal}, to_timeout(second: 15))

  defp package_ids(project) do
    Path.wildcard(Path.join(Export.dir(project), "*"))
    |> Enum.map(&Path.basename/1)
    |> Enum.filter(&Export.id?/1)
    |> Enum.sort()
  end
end
