defmodule Clay.CutConnectionsPrintingTest do
  # Printing an applied cut: full exports, replacements, scoping and immutability.
  # shared: application config bambu_cli, bambu_open, plugins_dir is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry
  @moduletag :integration
  import Clay.AccountsFixtures
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]

  alias Clay.{Accounts, CutConnections, CutPlan, Export, History, Project, Scene}
  alias Clay.CutPlan.Inspections
  alias Clay.Plugins.{Run, Runs}
  alias Clay.Projects.Record
  alias Clay.Scene.Object

  @moduletag spec: "clay.cut_plans.result_references"
  @endpoint ClayWeb.Endpoint

  # The real planners run from a registry copy that has them.
  setup_all do
    original = Application.fetch_env!(:clay, :plugins_dir)
    dir = Path.join(System.tmp_dir!(), "clay-cut-print-#{System.unique_integer([:positive])}")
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

  @neck_snap %{
    "cuts" => [%{"axis" => "z", "at" => 111}],
    "joint" => "snap",
    "connector" => "none",
    "allow_exterior_changes" => true
  }

  setup_all do
    if System.find_executable("uv"),
      do: applied_template(),
      else: %{applied_template: nil}
  end

  defp applied_template do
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

      applied =
        Map.merge(planned, %{
          candidate: run["candidate"],
          bundle: bundle,
          m: m,
          plan_run: run["id"]
        })

      accept!(applied)
      assert {:ok, applied_run} = apply!(applied)
      applied = Map.put(applied, :applied, applied_run)
      History.settle()
      applied_cache = applied.project.dir <> "-applied-cache"
      File.cp_r!(applied.project.dir, applied_cache)
      on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(applied_cache) end)
      %{applied_template: Map.put(applied, :cache, applied_cache)}
    after
      History.settle()
      stop_supervised!(:template_inspections)
      {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Inspections)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end
  end

  describe "printing an applied cut" do
    @describetag :clay_py
    @describetag timeout: to_timeout(minute: 8)

    setup %{applied_template: template} do
      :ok = Supervisor.terminate_child(Clay.Supervisor, Inspections)
      on_exit(fn -> {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Inspections) end)
      start_supervised!({Inspections, test_controller: self()})

      # Plain 3MFs: the same objects and build items on any machine, Bambu Studio or not.
      env = for key <- ~w(bambu_cli bambu_open)a, do: {key, Application.fetch_env(:clay, key)}
      Application.put_env(:clay, :bambu_cli, nil)

      on_exit(fn ->
        for {key, value} <- env do
          case value do
            {:ok, value} -> Application.put_env(:clay, key, value)
            :error -> Application.delete_env(:clay, key)
          end
        end
      end)

      clone_fixture(template)
    end

    @tag spec: [
           "clay.print_flow.scope",
           "clay.connector_printing.explicit_scope",
           "clay.print_flow.two_presses"
         ]
    test "C4 Print retains a replacement through a concurrent full export, reload and scoped retry",
         c do
      import Phoenix.LiveViewTest
      key = connector(c.project)
      assert {:ok, replacement} = CutConnections.reprint(c.project, key.id, slice: false)
      assert {:ok, full} = Export.run(c.project, slice: false)
      conn = ClayWeb.ConnCase.log_in_user(build_conn(), c.scope.user)
      path = "/p/#{c.project.id}?tab=print&export=#{replacement["export_id"]}"
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#print-done", "Back")
      assert has_element?(view, "#print-download[href*='#{replacement["export_id"]}']")
      refute has_element?(view, "#print-download[href*='#{full["export_id"]}']")
      assert Clay.Jobs.list(c.project.id) == []
      GenServer.stop(view.pid)
      {:ok, view, _} = live(conn, path)
      # A completed export has no Retry button. Fake its event to check scoped replay.
      refute has_element?(view, "#export-body [phx-click=export_again]")
      view |> with_target("#export-body") |> render_click("export_again", %{})
      assert %{success: 1} = Oban.drain_queue(queue: :exports)
      [job] = Enum.filter(Clay.Jobs.list(c.project.id), &(&1.kind == "export"))
      assert {:ok, next} = Clay.Export.PrintJob.await(job.id)
      assert next["scope"] == "replacement"
      assert next["predecessor"] == replacement["export_id"]
      assert [%{"objects" => [_]}] = next["plates"]

      expected =
        ClayWeb.Project.Live.Shared.project_path(%{assigns: %{project: c.project}}, %{
          "tab" => "print",
          "export" => next["export_id"]
        })

      patched = assert_patch(view, expected, 5_000) |> URI.parse()
      assert patched.path == "/p/#{c.project.id}"
      assert URI.decode_query(patched.query) == %{"tab" => "print", "export" => next["export_id"]}
      assert has_element?(view, "#print-download[href*='#{next["export_id"]}']")
      assert Export.last(c.project)["export_id"] == full["export_id"]
      GenServer.stop(view.pid)

      File.write!(
        Path.join(Export.package_dir(c.project, next["export_id"]), "report.json"),
        "tampered"
      )

      {:ok, broken, _} = live(conn, "/p/#{c.project.id}?tab=print&export=#{next["export_id"]}")
      assert has_element?(broken, "#export-failed", "missing or changed")

      for _ <- 1..2 do
        broken |> element("#export-body [phx-click=export_again]") |> render_click()
        Oban.drain_queue(queue: :exports)
        refute has_element?(broken, "#print-download[href]")
        assert Export.last(c.project)["export_id"] == full["export_id"]
      end
    end

    @tag spec: "clay.connector_printing.four_build_items"
    test "a full export prints both hosts, the key and one identical spare; the scene keeps one key",
         c do
      key = connector(c.project)
      cc = key.cut_connection
      hosts = Enum.map(cc["hosts"], & &1["id"])
      spare = key.id <> "-spare-1"
      scene_bytes = File.read!(Scene.path(c.project))

      assert {:ok, report} = Export.run(c.project, slice: false)
      items = items(report)
      assert Enum.sort(Map.keys(items)) == Enum.sort(hosts ++ [key.id, spare])

      for h <- hosts,
          do: assert(%{"copy_role" => "use", "copy" => 0, "source_object_id" => ^h} = items[h])

      assert %{"copy_role" => "use", "copy" => 0, "source_object_id" => k0} = items[key.id]
      assert %{"copy_role" => "spare", "copy" => 1, "source_object_id" => k1} = items[spare]
      assert k0 == key.id and k1 == key.id
      assert items[spare]["rotate"] == items[key.id]["rotate"]
      assert items[spare]["source_sha256"] == cc["connector_sha256"]
      assert items[key.id]["source_sha256"] == cc["connector_sha256"]

      assert [%{"objects" => printed}] =
               for(f <- report["filaments"], key.id in f["objects"], do: f)

      assert spare in printed

      # Four build items of four objects, the key's and the spare's mesh the same.
      %{meshes: meshes, items: placed} = model(c.project, report)
      assert map_size(meshes) == 4 and length(placed) == 4
      assert Enum.sort(Enum.map(placed, &elem(&1, 0))) == Enum.sort(Map.keys(meshes))
      assert items[key.id]["object_id"] != items[spare]["object_id"]
      assert meshes[items[key.id]["object_id"]] == meshes[items[spare]["object_id"]]

      for {oid, transform} <- placed do
        [item] = for {_, o} <- items, o["object_id"] == oid, do: o
        assert_turn(transform, item["turn_z"])
      end

      assert [row] = report["connections"]

      assert row == %{
               "connector" => key.id,
               "hosts" => hosts,
               "pair_sha256" => cc["pair_sha256"],
               "installed" => 1,
               "spares" => 1,
               "compatible" => true
             }

      assert [%{"objects" => [_]}] =
               for(%{"code" => "connector_development"} = i <- report["issues"], do: i)

      # The scene still holds one installed key and its two latches; no spare joins it.
      assert File.read!(Scene.path(c.project)) == scene_bytes
      scene = Scene.load(c.project)
      assert [_] = for(%Object{cut_connection: %{}} = o <- scene.objects, do: o)
      assert Scene.get(scene, spare) == nil
      assert length(for j <- scene.joints, key.id in [j["a"], j["b"]], do: j) == 2

      # Print mode lays out the same items, and a placement moves them without a turn.
      assert {:ok, layout} = Clay.Plates.run(c.project)
      assert Map.has_key?(layout["parts"], spare)
      printer = Clay.Settings.default_printer(c.project)

      assert :ok =
               Clay.Plates.put_custom(c.project, printer, [
                 [%{"id" => key.id, "at" => [60, 60], "turn_z" => 0}],
                 [%{"id" => spare, "at" => [150, 90], "turn_z" => 0}]
               ])

      assert {:ok, arranged} = Export.run(c.project, slice: false)
      arranged_items = items(arranged)
      assert %{"at" => [60.0, 60.0], "turn_z" => 0, "custom" => true} = arranged_items[key.id]
      assert %{"at" => [150.0, 90.0], "turn_z" => 0, "custom" => true} = arranged_items[spare]
      assert arranged_items[spare]["rotate"] == items[key.id]["rotate"]
      %{meshes: arranged_meshes, items: arranged_placed} = model(c.project, arranged)

      for id <- [key.id, spare] do
        oid = arranged_items[id]["object_id"]
        assert arranged_meshes[oid] == meshes[items[key.id]["object_id"]]
        assert_turn(List.keyfind(arranged_placed, oid, 0) |> elem(1), 0)
      end

      # A deliberate turn is the key's new rotation for both copies, and still untested.
      assert {:ok, _} = Export.orient(c.project, key.id, rotate: [0, 90, 0])
      assert {:ok, turned} = Export.run(c.project, slice: false)
      turned_items = items(turned)
      assert turned_items[key.id]["rotate"] == [0, 90, 0]
      assert turned_items[spare]["rotate"] == [0, 90, 0]
      assert Enum.any?(turned["issues"], &(&1["code"] == "connector_development"))
    end

    @tag spec: "clay.connector_printing.stored_replacement"
    test "reprint prints the saved key once, from its stored bytes, after the render and library changed",
         c do
      key = connector(c.project)
      cc = key.cut_connection
      assert {:ok, full} = Export.run(c.project, slice: false)
      full_mesh = mesh(c.project, full, key.id)

      # Whatever renders or generates now, a reprint prints what the cut saved.
      [host | _] = Enum.map(cc["hosts"], & &1["id"])
      render = Clay.Assembly.stl_path(c.project, key.id)
      File.cp!(Clay.Assembly.stl_path(c.project, host), render)
      File.write!(Clay.ScadLib.path(c.project), "// generated by a newer library\n")
      watched = [Scene.path(c.project), render, Clay.ScadLib.path(c.project)]
      before = Map.new(watched, &{&1, File.read!(&1)})
      runs = Runs.list(c.project)

      assert {:ok, a} = CutConnections.reprint(c.project, key.id, slice: false)

      for r <- [a] do
        assert %{"scope" => "replacement", "copy_policy" => "one", "input_hash" => nil} = r
        assert %{"makerworld" => nil, "objects" => [_]} = r
        assert [%{"objects" => [item]}] = r["plates"]
        assert %{"copy_role" => "replacement", "copy" => 0, "source_object_id" => id} = item
        assert id == key.id and item["id"] == key.id
        assert item["source_sha256"] == cc["connector_sha256"]
        assert mesh(c.project, r, key.id) == full_mesh

        assert {:ok, saved} =
                 Export.package_file(c.project, r["export_id"], "input/#{key.id}.stl")

        assert sha256(saved) == cc["connector_sha256"]

        assert r["connection"] ==
                 Map.merge(cc, %{
                   "connector" => key.id,
                   "qualification" => %{
                     "status" => "development",
                     "text" => "Geometry checked. Printing and repair are not yet qualified."
                   }
                 })

        assert Enum.any?(r["issues"], &(&1["code"] == "connector_development"))
        assert {:ok, %{"stale" => false}} = Export.get(c.project, r["export_id"])
      end

      # It prints in the material the full export gave the key.
      [material] = for f <- full["filaments"], key.id in f["objects"], do: f["material"]
      assert [%{"material" => ^material, "objects" => [_]}] = a["filaments"]

      # Nothing ran, rendered or saved, and the latest full export is still the full one.
      assert Runs.list(c.project) == runs
      assert Map.new(watched, &{&1, File.read!(&1)}) == before
      assert Export.last(c.project)["export_id"] == full["export_id"]

      # The tool calls the same entry and announces its own package.
      assert %{isError: false, content: [%{text: text} | _]} =
               Clay.MCP.Tools.Export.run(
                 "reprint_connector",
                 %{"connector" => key.id, "slice" => false},
                 c.project
               )

      assert text =~ "Reprinted #{key.id}" and text =~ "one copy and no spare"
      assert text =~ "Printing and repair are not yet qualified."

      assert %{"export_id" => id, "scope" => "replacement", "files" => [%{"path" => path}]} =
               entry = List.last(Clay.Chat.history(c.project))

      assert {:ok, %{"file" => ^path} = r} = Export.get(c.project, id)
      assert entry["manifest_sha256"] == r["manifest_sha256"]
      assert entry["open"] == nil
      assert id != a["export_id"]

      # open: true opens the new package's working copy; a launcher that fails still
      # leaves the package announced.
      log = Path.join(c.project.dir, "opened.log")

      for {status, said} <- [
            {3, "It didn't open in Bambu Studio"}
          ] do
        launcher = Path.join(c.project.dir, "launcher-#{status}.sh")
        File.write!(launcher, "#!/bin/sh\necho \"$@\" >> #{log}\nexit #{status}\n")
        File.chmod!(launcher, 0o755)
        Application.put_env(:clay, :bambu_open, [launcher])
        args = %{"connector" => key.id, "slice" => false, "open" => true}

        assert %{isError: false, content: [%{text: text} | _]} =
                 Clay.MCP.Tools.Export.run("reprint_connector", args, c.project)

        assert text =~ said

        %{"export_id" => opened, "scope" => "replacement"} =
          List.last(Clay.Chat.history(c.project))

        assert {:ok, report} = Export.get(c.project, opened)
        copy = Path.join([c.project.dir, "export/open", opened, Path.basename(report["file"])])
        assert List.last(String.split(File.read!(log), "\n", trim: true)) == copy
      end
    end

    @tag spec: "clay.connector_printing.stored_replacement"
    test "reprint refuses a host's id, a changed host, print extras and gone bytes, and leaves no package",
         c do
      key = connector(c.project)
      [host | _] = Enum.map(key.cut_connection["hosts"], & &1["id"])
      assert {:ok, a} = CutConnections.reprint(c.project, key.id, slice: false)
      listing = fn -> Enum.sort(File.ls!(Export.dir(c.project))) end
      before = listing.()

      assert {:error, msg} = CutConnections.reprint(c.project, host, slice: false)
      assert msg =~ "#{host} is a host of #{key.id}: reprint #{key.id} instead."

      assert {:error, :not_connector, _} =
               CutConnections.check(c.project, Scene.load(c.project), host)

      # Scenes that validation keeps off disk still refuse here, from the bytes alone.
      scene = Scene.load(c.project)
      wrong_pair = Map.put(key.cut_connection, "pair_sha256", String.duplicate("0", 64))
      no_host = %{scene | objects: Enum.reject(scene.objects, &(&1.id == host))}
      scad = %{key | source: %{"type" => "scad", "file" => "key.scad"}}

      for {changed, text} <- [
            {replace(scene, %{key | cut_connection: wrong_pair}),
             "The pairing of #{key.id} changed"},
            {no_host, "Host #{host} is gone"},
            {replace(scene, scad), "#{key.id} no longer prints from a mesh"}
          ] do
        assert {:error, :incompatible, msg} = CutConnections.check(c.project, changed, key.id)
        assert msg =~ text
      end

      # A host a later plugin changed no longer pairs with the stored key.
      assert {:ok, grow} =
               Run.plan(c.project, %{"plugin" => "grow", "inputs" => %{"object" => host}})

      assert {:ok, _} = execute(c.project, grow)

      assert {:error, msg} = CutConnections.reprint(c.project, key.id, slice: false)
      assert msg =~ "Host #{host} changed since the cut, so Clay can't claim a reprint fits."

      assert {:error, :incompatible, _} =
               CutConnections.check(c.project, Scene.load(c.project), key.id)

      # The earlier replacement stays downloadable, labelled stale.
      assert {:ok, %{"stale" => true, "stale_reason" => reason}} =
               Export.get(c.project, a["export_id"])

      assert reason =~ "Host #{host} changed"
      rel = Path.relative_to(a["file"], "export/#{a["export_id"]}")
      assert {:ok, _} = Export.package_file(c.project, a["export_id"], rel)

      # A full export still prints the scene, and says the pairing changed.
      assert {:ok, full} = Export.run(c.project, slice: false)
      assert [%{"connector" => k, "compatible" => false}] = full["connections"]
      assert k == key.id

      assert [%{"objects" => [^k], "message" => changed}] =
               for(%{"code" => "cut_pairing_changed"} = i <- full["issues"], do: i)

      assert changed =~ "Host #{host} changed since the cut"

      # Restoring the cut's revision pairs them again.
      assert {:ok, _} = History.restore(c.project, c.applied["history"]["after"])
      assert {:ok, %{"stale" => false}} = Export.get(c.project, a["export_id"])
      assert {:ok, again} = CutConnections.reprint(c.project, key.id, slice: false)
      before = before ++ [full["export_id"], again["export_id"], "latest.json"]

      # A later plugin run on the connector itself makes it another connector.
      assert {:ok, grow} =
               Run.plan(c.project, %{"plugin" => "grow", "inputs" => %{"object" => key.id}})

      assert {:ok, _} = execute(c.project, grow)
      assert {:error, msg} = CutConnections.reprint(c.project, key.id, slice: false)
      assert msg =~ "#{key.id} was changed by grow after its cut"
      assert msg =~ "Take that change back first"
      assert {:ok, _} = History.restore(c.project, c.applied["history"]["after"])

      # Print extras only a full export's plugins write refuse a reprint.
      print = Map.put(key.print, "extras", %{"tag" => %{"note" => "hi"}})
      {:ok, _} = Scene.update_object(c.project, key.id, %{"print" => print})
      assert {:error, msg} = CutConnections.reprint(c.project, key.id, slice: false)
      assert msg =~ "has print extras"
      {:ok, _} = Scene.update_object(c.project, key.id, %{"print" => key.print})

      # Changed or gone saved bytes leave nothing compatible to reprint.
      saved = Path.join(c.project.dir, key.source["file"])
      File.write!(saved, File.read!(saved) <> "\n")
      assert {:error, msg} = CutConnections.reprint(c.project, key.id, slice: false)
      assert msg =~ "The saved bytes of #{key.id} changed since the cut"

      assert {:error, :missing, _} =
               CutConnections.check(c.project, Scene.load(c.project), key.id)

      File.rm!(saved)
      assert {:error, msg} = CutConnections.reprint(c.project, key.id, slice: false)
      assert msg =~ "is gone, so there is no compatible connector to reprint."

      assert {:error, :missing, _} =
               CutConnections.check(c.project, Scene.load(c.project), key.id)

      assert {:error, msg} = Export.again(c.project, a["export_id"], slice: false)
      assert msg =~ "is gone"
      assert listing.() |> Enum.sort() == Enum.sort(before)
    end

    @tag spec: [
           "clay.connector_printing.explicit_scope",
           "clay.connector_printing.immutable_export"
         ]
    test "shared print jobs and coordinator reload never replace a stored one-copy result with latest full",
         c do
      alias Clay.Export.PrintJob
      key = connector(c.project)
      scene = Scene.load(c.project)
      assert {:ok, stored} = CutConnections.check(c.project, scene, key.id)

      replacement =
        Export.start(c.project, slice: false, replacement: Map.put(stored, :scene, scene))

      assert %{success: 1} = Oban.drain_queue(queue: :exports)
      assert {:ok, a} = PrintJob.await(replacement)
      assert a["job_id"] == replacement
      assert a["scope"] == "replacement"
      assert Map.keys(items(a)) == [key.id]

      full = Export.start(c.project, slice: false)
      assert %{success: 1} = Oban.drain_queue(queue: :exports)
      assert {:ok, b} = PrintJob.await(full)
      assert b["scope"] == "full"
      assert map_size(items(b)) == 4
      assert a["export_id"] != b["export_id"]
      assert Export.last(c.project)["export_id"] == b["export_id"]

      assert :ok = Supervisor.terminate_child(Clay.Supervisor, PrintJob)
      assert {:ok, _} = Supervisor.restart_child(Clay.Supervisor, PrintJob)
      assert {:error, interrupted} = PrintJob.await(replacement)
      assert interrupted =~ "interrupted"
      assert {:ok, restored} = Export.get(c.project, a["export_id"])
      assert restored["scope"] == "replacement"
      assert Map.keys(items(restored)) == [key.id]
      assert restored["connection"]["connector_sha256"] == key.cut_connection["connector_sha256"]
      rel = Path.relative_to(a["file"], "export/#{a["export_id"]}")
      File.rm!(Path.join(c.project.dir, a["file"]))
      assert {:error, :missing} = Export.package_file(c.project, a["export_id"], rel)
      assert {:error, refusal} = Export.open_report(c.project, a["export_id"])
      assert refusal =~ a["export_id"]
      refute refusal =~ b["export_id"]
    end

    @tag spec: "clay.connector_printing.explicit_scope"
    test "a replacement and a full export finishing together keep their own packages; successors keep the scope",
         c do
      key = connector(c.project)
      test = self()

      hold = fn name ->
        fn
          :staged ->
            send(test, {:staged, name, self()})
            receive do: (:go -> :ok)

          _ ->
            :ok
        end
      end

      # A replacement waits, complete in its temporary folder, while a full export finishes.
      a_task =
        Task.async(fn ->
          CutConnections.reprint(c.project, key.id, slice: false, barrier: hold.(:a))
        end)

      assert_receive {:staged, :a, a_pid}, 120_000
      assert {:ok, b} = Export.run(c.project, slice: false)
      send(a_pid, :go)
      assert {:ok, a} = Task.await(a_task, :infinity)

      # Then a full export waits while a replacement finishes.
      b2_task = Task.async(fn -> Export.run(c.project, slice: false, barrier: hold.(:b2)) end)
      assert_receive {:staged, :b2, b2_pid}, 120_000
      assert {:ok, a2} = CutConnections.reprint(c.project, key.id, slice: false)
      send(b2_pid, :go)
      assert {:ok, b2} = Task.await(b2_task, :infinity)

      for r <- [a, a2] do
        id = r["export_id"]

        assert {:ok, %{"scope" => "replacement", "plates" => [%{"objects" => [_]}]}} =
                 Export.get(c.project, id)

        files = Map.keys(manifest(c.project, id)["files"])
        assert Enum.count(files, &String.starts_with?(&1, "stl/")) == 1
        refute "makerworld.md" in files
      end

      for r <- [b, b2] do
        files = Map.keys(manifest(c.project, r["export_id"])["files"])
        assert Enum.count(files, &String.starts_with?(&1, "stl/")) == 4
        refute Enum.any?(files, &String.contains?(&1, "replacement"))
      end

      # The latest is the last full export to finish, never a replacement.
      assert Export.last(c.project)["export_id"] == b2["export_id"]

      # Export again and a printer change make one-copy replacements that follow A.
      a_id = a["export_id"]
      assert {:ok, s1} = Export.again(c.project, a_id, slice: false)
      assert {:ok, s2} = Export.again(c.project, a_id, printer: "a1mini", slice: false)

      for s <- [s1, s2] do
        assert %{"scope" => "replacement", "predecessor" => ^a_id} = s
        assert [%{"objects" => [%{"copy_role" => "replacement"}]}] = s["plates"]
      end

      assert s2["printer_id"] == "a1mini" and s1["printer_id"] == a["printer_id"]

      b_id = b["export_id"]

      assert {:ok, %{"scope" => "full", "predecessor" => ^b_id} = f} =
               Export.again(c.project, b_id, slice: false)

      assert {:error, msg} = CutConnections.reprint(c.project, key.id, predecessor: b_id)
      assert msg =~ "isn't a replacement of the cut #{key.id} belongs to now"

      # Open hands Bambu Studio a working copy of A's checked 3MF; only the launcher is a stand-in.
      log = Path.join(c.project.dir, "opened.log")
      launcher = Path.join(c.project.dir, "launcher.sh")
      File.write!(launcher, "#!/bin/sh\necho \"$@\" >> #{log}\n")
      File.chmod!(launcher, 0o755)
      Application.put_env(:clay, :bambu_open, [launcher])

      assert {:ok, opened} = Export.open_report(c.project, a_id)
      assert opened == Path.join([c.project.dir, "export/open", a_id, Path.basename(a["file"])])
      assert File.read!(log) == opened <> "\n"
      rel = Path.basename(a["file"])
      {:ok, package} = Export.package_file(c.project, a_id, rel)
      assert File.read!(opened) == package

      # A save in Bambu Studio lands in the working copy, and the package stays whole.
      File.write!(opened, "saved by Bambu Studio")
      assert {:ok, ^package} = Export.package_file(c.project, a_id, rel)
      assert {:ok, ^opened} = Export.open_report(c.project, a_id)
      assert File.read!(opened) == "saved by Bambu Studio"

      # Open in Bambu Studio opens the latest full package's working copy, not a replacement.
      f_copy = Path.join([c.project.dir, "export/open", f["export_id"], Path.basename(f["file"])])
      assert {:ok, ^f_copy} = Clay.Studio.open_in_slicer(c.project)
      assert List.last(String.split(File.read!(log), "\n", trim: true)) == f_copy
    end

    @tag spec: "clay.connector_printing.immutable_export"
    test "a replacement package outlives a later full export and a restore, then refuses once a file changes",
         c do
      key = connector(c.project)
      assert {:ok, a} = CutConnections.reprint(c.project, key.id, slice: false)
      a_id = a["export_id"]
      a_bytes = package_bytes(c.project, a_id)
      assert {:ok, b} = Export.run(c.project, slice: false)
      assert {:ok, _} = History.restore(c.project, c.applied["history"]["before"])
      assert Scene.get(Scene.load(c.project), key.id) == nil
      assert package_bytes(c.project, a_id) == a_bytes
      assert {:ok, %{"stale" => true}} = Export.get(c.project, a_id)

      conn = fn -> ClayWeb.ConnCase.log_in_user(build_conn(), c.scope.user) end
      url = fn rel -> "/files/#{c.project.id}/export/#{a_id}/#{rel}" end

      for {rel, bytes} <- a_bytes, rel != "manifest.json" do
        response = get(conn.(), url.(rel))
        assert response.status == 200, rel
        assert response.resp_body == bytes
      end

      assert get(conn.(), url.("manifest.json")).status == 404
      assert get(conn.(), url.("stl/other.stl")).status == 404
      assert get(conn.(), "/files/#{c.project.id}/export/.tmp-#{a_id}/report.json").status == 404

      # One changed byte: download and open refuse in A's scope, and nothing replaces it.
      log = Path.join(c.project.dir, "opened.log")
      launcher = Path.join(c.project.dir, "launcher.sh")
      File.write!(launcher, "#!/bin/sh\necho \"$@\" >> #{log}\n")
      File.chmod!(launcher, 0o755)
      Application.put_env(:clay, :bambu_open, [launcher])
      listing = Enum.sort(File.ls!(Export.dir(c.project)))
      rel = Path.basename(a["file"])
      path = Path.join(c.project.dir, a["file"])
      File.write!(path, :binary.part(a_bytes[rel], 0, byte_size(a_bytes[rel]) - 1) <> "!")

      # Manifest verification and open_report refuse the changed package, while owner-mode
      # HTTP download still serves the on-disk file (no-store) and returns 404 when deleted.
      assert {:error, :changed} = Export.package_file(c.project, a_id, rel)

      response = get(conn.(), url.(rel))
      assert response.status == 200
      assert Plug.Conn.get_resp_header(response, "cache-control") == ["private, no-store"]
      assert {:error, msg} = Export.open_report(c.project, a_id)
      assert msg =~ "won't use it or put another export in its place"
      refute File.exists?(log)

      [stl | _] = for {"stl/" <> _ = r, _} <- a_bytes, do: r
      File.rm!(Path.join([c.project.dir, "export", a_id, stl]))
      assert {:error, :missing} = Export.package_file(c.project, a_id, stl)
      assert get(conn.(), url.(stl)).status == 404

      assert Export.last(c.project)["export_id"] == b["export_id"]
      assert Enum.sort(File.ls!(Export.dir(c.project))) == listing

      # Another cut takes the connector's id: A is stale, and a replacement can't follow
      # it, or follow a package that lost a file.
      c = cut!(c, put_in(@neck_snap, ["cuts", Access.at(0), "at"], 110))
      assert connector(c.project).id == key.id
      assert {:ok, again} = CutConnections.reprint(c.project, key.id, slice: false)
      File.write!(path, a_bytes[rel])
      File.write!(Path.join([c.project.dir, "export", a_id, stl]), a_bytes[stl])
      assert {:ok, %{"stale" => true, "stale_reason" => reason}} = Export.get(c.project, a_id)
      assert reason == "#{key.id} now belongs to another cut."
      assert {:error, msg} = CutConnections.reprint(c.project, key.id, predecessor: a_id)
      assert msg =~ "isn't a replacement of the cut #{key.id} belongs to now"

      again_report = Path.join([c.project.dir, "export", again["export_id"], "report.json"])
      File.write!(again_report, File.read!(again_report) <> " ")

      assert {:error, msg} =
               CutConnections.reprint(c.project, key.id, predecessor: again["export_id"])

      assert msg =~ "won't use it or put another export in its place"
    end
  end

  defp cut!(c, params) do
    {run, m} = plan!(c.project, "split", "neck", params)
    {:ok, bundle} = CutPlan.lookup(c.scope, c.project, run["candidate"])
    c = Map.merge(c, %{candidate: run["candidate"], bundle: bundle, m: m, plan_run: run["id"]})
    accept!(c)
    assert {:ok, applied} = apply!(c)
    Map.put(c, :applied, applied)
  end

  defp replace(scene, %Object{id: id} = o),
    do: %{scene | objects: Enum.map(scene.objects, &if(&1.id == id, do: o, else: &1))}

  defp connector(project) do
    [key] = for %Object{cut_connection: %{}} = o <- Scene.load(project).objects, do: o
    key
  end

  defp items(report),
    do: for(p <- report["plates"], o <- p["objects"], into: %{}, do: {o["id"], o})

  # The 3MF's object meshes by id, and its build items with their transforms.
  defp model(project, report) do
    path = String.to_charlist(Path.join(project.dir, report["file"]))
    {:ok, files} = :zip.extract(path, [:memory])
    {_, xml} = List.keyfind(files, ~c"3D/3dmodel.model", 0)
    objects = Regex.scan(~r/<object id="(\d+)"[^>]*>(.*?)<\/object>/s, xml)
    meshes = for [_, id, mesh] <- objects, into: %{}, do: {String.to_integer(id), mesh}

    items =
      for [_, id, t] <- Regex.scan(~r/<item objectid="(\d+)" transform="([^"]+)"/, xml),
          do: {String.to_integer(id), t |> String.split() |> Enum.map(&elem(Float.parse(&1), 0))}

    %{meshes: meshes, items: items}
  end

  defp mesh(project, report, id) do
    %{meshes: meshes} = model(project, report)
    meshes[items(report)[id]["object_id"]]
  end

  # A build item's turn about Z and nothing else: [c s 0 -s c 0 0 0 1 x y 0].
  defp assert_turn([a, b, c, d, e, f, g, h, i | _], turn_z) do
    r = turn_z * :math.pi() / 180
    {cos, sin} = {:math.cos(r), :math.sin(r)}
    want = [cos, sin, 0, -sin, cos, 0, 0, 0, 1]

    for {got, want} <- Enum.zip([a, b, c, d, e, f, g, h, i], want),
        do: assert_in_delta(got, want, 1.0e-6)
  end

  defp manifest(project, id),
    do: Jason.decode!(File.read!(Path.join([Export.dir(project), id, "manifest.json"])))

  defp package_bytes(project, id) do
    root = Path.join(Export.dir(project), id)

    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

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
