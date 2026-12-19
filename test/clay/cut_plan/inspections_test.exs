defmodule Clay.CutPlan.InspectionsTest do
  # The covered-mutation tests trace Clay Local's own owner, which every scene and
  # settings write in the run calls, so this module runs alone.
  # shared: application config settings_file is global
  use Clay.DataCase, async: false
  alias Clay.Projects.Record

  @moduletag area: :geometry

  import Clay.AccountsFixtures

  alias Clay.{Accounts, History, Project, Scene, Settings}
  alias Clay.CutPlan.Inspections
  alias ClayWeb.SceneActions

  @moduletag spec: "clay.cut_plans.owner_choice"

  setup do
    scope = user_scope_fixture()
    slug = "cut_inspection_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), slug)
    workspace = dir
    {:ok, project} = Clay.Projects.create(scope, "Cut inspection", workspace: dir)
    File.rm!(Path.join(project.dir, project.main))
    project = Clay.Projects.update(project, main: "box.scad")

    on_exit(fn ->
      History.settle()
      File.rm_rf!(workspace)
    end)

    dir = project.dir

    # How a covered mutation names this project: its id and real root.
    {:ok, root} = Clay.Projects.safe_path(project, ".")
    %{scope: scope, project: project, dir: dir, marker: {:project, project.id, root}}
  end

  describe "a synthetic inspection" do
    setup %{scope: scope} do
      owner = start_supervised!({Inspections, name: nil, test_controller: self()})
      token = Accounts.generate_user_session_token(scope.user)
      bundle = synthetic_bundle()

      %{
        owner: owner,
        token: token,
        session: Inspections.browser_session(token),
        source: %{"id" => "box", "source" => %{"type" => "mesh", "file" => "box.stl"}},
        bundle: bundle,
        descriptor: Map.take(bundle, ~w(id manifest_sha256)),
        options: [server: owner]
      }
    end

    test "registers, loads and accepts in distinct steps, read only by an authorized consumer",
         c do
      handle = open(c)
      {:ok, initial} = Inspections.status(handle, c.options)
      refute initial.exterior or initial.loaded or initial.accepted

      assert {:error, %{value: "missing or not accepted"}} =
               Inspections.checked_read(c.scope, c.project, c.descriptor, c.options)

      {:ok, registered} = checked(c, handle, :register, c.descriptor)
      assert registered.registered and not registered.loaded and not registered.accepted
      ack = acknowledgement(registered)

      {:ok, loaded} =
        checked(c, handle, :loaded, %{ack | "assets" => Enum.reverse(ack["assets"])})

      assert loaded.loaded and not loaded.accepted and not loaded.exterior
      {:ok, accepted} = checked(c, handle, :accept, ack)
      assert accepted.accepted and accepted.exterior

      parent = self()

      start_supervised!(
        {Task,
         fn ->
           read = Inspections.checked_read(c.scope, c.project, c.descriptor, c.options)
           send(parent, {:consumer, read})
           send(parent, {:other_process, Inspections.status(handle, c.options)})
         end}
      )

      assert_receive {:consumer, {:ok, %{accepted: true}}}, 10_000
      assert_receive {:other_process, {:error, :forbidden}}, 10_000

      # Someone else's read, or a malformed one, learns nothing and leaves acceptance alone.
      assert {:error, :forbidden} =
               Inspections.checked_read(user_scope_fixture(), c.project, c.descriptor, c.options)

      assert {:error, %{value: "malformed"}} =
               Inspections.checked_read(nil, nil, %{}, c.options)

      assert {:error, :forbidden} = GenServer.call(c.owner, {:read, nil, nil, %{}, []})
      assert {:ok, %{accepted: true, loaded: true}} = Inspections.status(handle, c.options)
    end

    test "a partial, duplicated, stale or foreign acknowledgement refuses and keeps the registration",
         c do
      handle = open(c)
      {:ok, registered} = checked(c, handle, :register, c.descriptor)
      ack = acknowledgement(registered)

      for bad <- [
            Map.put(ack, "assets", tl(ack["assets"])),
            Map.put(ack, "assets", [hd(ack["assets"]) | ack["assets"]]),
            Map.put(ack, "candidate", %{"id" => "other"}),
            Map.put(ack, "patch", %{}),
            Map.put(ack, "pose", %{}),
            Map.put(ack, "generation", "old"),
            %{"assets_loaded" => true}
          ] do
        assert {:error, %{code: "unavailable"}} =
                 Inspections.check(handle, :loaded, bad, c.options)

        assert {:ok, %{registered: true, loaded: false}} = Inspections.status(handle, c.options)
      end

      assert {:error, %{code: "unavailable"}} = Inspections.check(handle, :accept, ack, c.options)
      {:ok, _} = checked(c, handle, :register, c.descriptor)

      assert {:error, %{code: "unavailable"}} =
               Inspections.check(handle, :loaded, ack, c.options),
             "an acknowledgement from before re-registration is old"
    end

    test "a consumer's read neither clears acceptance nor leaks it to someone else", c do
      handle = open(c)
      accepted = accept(c, handle)
      reader = [server: c.owner, timeout: 0]

      assert {:error, %{code: "deadline"}} =
               Inspections.checked_read(c.scope, c.project, c.descriptor, reader)

      assert {:ok, %{accepted: true}} = Inspections.status(handle, c.options)

      for timeout <- [:infinity, nil, -1, 1.5] do
        assert {:error, %{field: "timeout"}} =
                 Inspections.checked_read(c.scope, c.project, c.descriptor,
                   server: c.owner,
                   timeout: timeout
                 )

        assert {:error, %{field: "timeout"}} =
                 Inspections.check(handle, :loaded, acknowledgement(accepted),
                   server: c.owner,
                   timeout: timeout
                 )
      end

      # Someone else gets the same answer whether or not anything was accepted.
      stranger = user_scope_fixture()

      other =
        Map.put(c.descriptor, "id", String.duplicate("f", 64) <> "." <> String.duplicate("f", 64))

      for descriptor <- [c.descriptor, other] do
        assert {:error, :forbidden} =
                 Inspections.checked_read(stranger, c.project, descriptor, c.options)
      end

      assert {:ok, %{accepted: true}} = Inspections.status(handle, c.options)
    end

    test "a read that loses its acceptance to a reload meanwhile leaves the reload alone", c do
      handle = open(c, :validated)
      accepted = accept(c, handle, held: true)
      parent = self()

      start_supervised!(
        {Task,
         fn ->
           send(
             parent,
             {:read, Inspections.checked_read(c.scope, c.project, c.descriptor, c.options)}
           )
         end}
      )

      assert_receive {:cut_plan_barrier, reader, read}, 10_000
      {:ok, check} = Inspections.check(handle, :loaded, acknowledgement(accepted), c.options)
      assert_receive {:cut_plan_barrier, loader, ^check}, 10_000
      send(loader, {:continue, check})
      assert_receive {:cut_plan_checked, ^check, {:ok, %{loaded: true, accepted: false}}}, 10_000
      send(reader, {:continue, read})
      assert_receive {:read, {:error, %{value: "not accepted"}}}, 10_000
      assert {:ok, %{registered: true, loaded: true}} = Inspections.status(handle, c.options)
    end

    test "a read whose own task dies keeps the acceptance it read", c do
      handle = open(c, :validated)
      accept(c, handle, held: true)
      parent = self()

      start_supervised!(
        {Task,
         fn ->
           send(
             parent,
             {:read, Inspections.checked_read(c.scope, c.project, c.descriptor, c.options)}
           )
         end}
      )

      assert_receive {:cut_plan_barrier, reader, _read}, 10_000
      Process.exit(reader, :kill)
      assert_receive {:read, {:error, %{stage: "validation", field: "task"}}}, 10_000
      assert {:ok, %{accepted: true}} = Inspections.status(handle, c.options)
    end

    test "each request binds the part's pose as it is then, and only that part's", c do
      handle = open(c)
      moved = put_in(c.source, ["transform"], %{"translate" => [5, 0, 0], "rotate" => [0, 0, 0]})

      assert {:error, :forbidden} =
               Inspections.begin_request(handle, %{"id" => "other"}, c.options)

      assert {:ok, _} = Inspections.begin_request(handle, moved, c.options)
      {:ok, registered} = checked(c, handle, :register, c.descriptor)
      assert registered.binding.pose == moved
    end

    test "only a browser opens one: Scope, Session, LocalActor and labels can't", c do
      for actor <- [
            c.scope,
            %Clay.Sessions.Session{
              tenant_id: c.scope.tenant_id,
              project_id: c.project.id,
              state: :active
            },
            %Clay.MCP.LocalActor{tenant_id: c.scope.tenant_id, project_id: c.project.id},
            %{"source" => "user", "owner" => c.scope.user.id, "agent" => false}
          ] do
        assert {:error, :forbidden} =
                 Inspections.open(actor, c.project, c.source, c.session, c.options)
      end

      moved = %{c.project | dir: Path.dirname(c.project.dir)}

      assert {:error, :forbidden} =
               Inspections.test_open(c.owner, c.scope, moved, c.source, c.session, c.bundle)

      assert {:error, :forbidden} =
               Inspections.test_open(c.owner, c.scope, c.project, c.source, c.token, c.bundle),
             "the token itself isn't the session reference"

      Accounts.delete_user_session_token(c.token)

      assert {:error, :forbidden} =
               Inspections.test_open(c.owner, c.scope, c.project, c.source, c.session, c.bundle)
    end

    test "OFF, close, reopen and covered mutations defeat a check already running", c do
      for action <- [:off, :close, :reopen, :mutation] do
        handle = open(c, :before)
        {:ok, check} = Inspections.check(handle, :register, c.descriptor, c.options)
        assert_receive {:cut_plan_barrier, worker, ^check}, 10_000
        {:ok, before} = Inspections.status(handle, c.options)

        case action do
          :off ->
            :ok = Inspections.revoke(handle, c.options)
            {:ok, state} = Inspections.status(handle, c.options)
            assert state.generation != before.generation

          :close ->
            :ok = Inspections.close(handle, c.options)

          :reopen ->
            open(c)

          :mutation ->
            [a, b] = [make_ref(), make_ref()]
            :ok = GenServer.call(c.owner, {:mutation_begin, a, c.marker})
            :ok = GenServer.call(c.owner, {:mutation_begin, b, c.marker})
            :ok = GenServer.call(c.owner, {:mutation_end, a})
            {:ok, state} = Inspections.status(handle, c.options)
            assert state.busy and state.generation != before.generation

            # The other mutation still runs, so nothing can register meanwhile.
            assert {:error, %{value: "busy"}} =
                     Inspections.check(handle, :register, c.descriptor, c.options)

            :ok = GenServer.call(c.owner, {:mutation_end, b})
        end

        send(worker, {:continue, check})
        assert_receive {:cut_plan_checked, ^check, {:error, %{code: "unavailable"}}}, 10_000
      end
    end

    test "the original deadline covers dispatch and the wait at a barrier", c do
      handle = open(c, :before)

      {:ok, check} =
        Inspections.check(handle, :register, c.descriptor, [timeout: 25] ++ c.options)

      assert_receive {:cut_plan_barrier, worker, ^check}, 10_000
      Process.send_after(self(), :deadline_elapsed, 30)
      assert_receive :deadline_elapsed, 10_000
      send(worker, {:continue, check})
      assert_receive {:cut_plan_checked, ^check, {:error, %{code: "deadline"}}}, 10_000
    end

    test "a revoked session or moved project root can't cross a completed validation", c do
      for change <- [:session, :root] do
        token = Accounts.generate_user_session_token(c.scope.user)
        c = %{c | token: token, session: Inspections.browser_session(token)}
        handle = open(c, :validated)
        {:ok, check} = Inspections.check(handle, :register, c.descriptor, c.options)
        assert_receive {:cut_plan_barrier, worker, ^check}, 10_000

        case change do
          :session ->
            Accounts.delete_user_session_token(token)

          :root ->
            Repo.get!(Record, c.project.id)
            |> Ecto.Changeset.change(dir: c.project.dir <> "-moved")
            |> Repo.update!()
        end

        send(worker, {:continue, check})
        assert_receive {:cut_plan_checked, ^check, {:error, :forbidden}}, 10_000
        {:ok, state} = Inspections.status(handle, c.options)
        refute state.accepted or state.registered
      end
    end

    test "a lost browser or a restarted owner leaves no handle behind", c do
      parent = self()

      # The browser here is the controller of an owner of its own.
      browser =
        start_supervised!(
          {Task,
           fn ->
             receive do
               {:owner, owner} ->
                 opened =
                   Inspections.test_open(owner, c.scope, c.project, c.source, c.session, c.bundle)

                 send(parent, {:opened, opened})
                 receive do: (:leave -> :ok)
             end
           end},
          id: :browser
        )

      owner = start_supervised!({Inspections, name: nil, test_controller: browser}, id: :owner)
      send(browser, {:owner, owner})
      assert_receive {:opened, {:ok, handle, ^owner}}, 10_000
      assert {:error, :forbidden} = Inspections.status(handle, server: owner)
      ref = Process.monitor(browser)
      send(browser, :leave)
      assert_receive {:DOWN, ^ref, :process, ^browser, :normal}, 10_000
      assert :sys.get_state(owner).entries == %{}

      handle = open(c)
      {:ok, _} = checked(c, handle, :register, c.descriptor)
      :ok = stop_supervised(Inspections)
      replacement = start_supervised!({Inspections, name: nil, test_controller: self()})
      assert {:error, :forbidden} = Inspections.status(handle, server: replacement)

      {:ok, reopened, _} =
        Inspections.test_open(replacement, c.scope, c.project, c.source, c.session, c.bundle)

      {:ok, state} = Inspections.status(reopened, server: replacement)
      refute state.registered or state.loaded or state.accepted or state.exterior
    end
  end

  describe "covered mutations" do
    setup do
      owner = Process.whereis(Inspections)
      :erlang.trace(owner, true, [:receive])
      on_exit(fn -> :erlang.trace(owner, false, [:receive]) end)

      # This run's own settings file, as Clay.SettingsTest has.
      previous = Application.get_env(:clay, :settings_file)

      file =
        Path.join(
          System.tmp_dir!(),
          "clay-inspections-settings-#{System.unique_integer([:positive])}.json"
        )

      Application.put_env(:clay, :settings_file, file)

      on_exit(fn ->
        Application.put_env(:clay, :settings_file, previous)
        File.rm(file)
      end)

      %{global: owner}
    end

    test "Scene's save, change, replace and delete stay busy through their outer call", c do
      scope = c.marker
      assert :ok = Scene.save(c.project, Scene.from_map(%{"objects" => []}))
      parent = self()

      writer =
        start_supervised!(
          {Task,
           fn ->
             result =
               Scene.change(c.project, fn scene ->
                 :ok = Scene.save(c.project, scene)
                 send(parent, :inner_save_returned)
                 receive do: (:finish -> {:ok, scene, :changed})
               end)

             send(parent, {:changed, result})
           end}
        )

      assert_receive :inner_save_returned, 10_000
      assert mutations(c.global, scope) == 1
      send(writer, :finish)
      assert_receive {:changed, {:ok, :changed}}, 10_000
      assert mutations(c.global, scope) == 0
      assert :ok = Scene.replace_file(c.project, ~s({"version":1,"objects":[]}))
      assert :ok = Scene.replace_file(c.project, nil)
      refute File.exists?(Scene.path(c.project))
      assert mutations(c.global, scope) == 0
    end

    test "setting a broken scene aside goes through the project's mutation", c do
      File.write!(Scene.path(c.project), "broken scene bytes")
      assert {:ok, name} = SceneActions.set_aside_scene(c.project)
      assert File.read!(Project.path(c.project, name)) == "broken scene bytes"
      refute File.exists?(Scene.path(c.project))
      assert_mutation_began(c.global, self(), c.marker)
    end

    @tag :openscad
    test "a History restore stays busy from its first source copy through its render", c do
      %{project: p, dir: dir, global: owner} = c
      File.write!(Path.join(dir, "box.scad"), "cube(10);\n")
      File.write!(Scene.path(p), ~s({"version":1,"objects":[]}))
      assert {:ok, _} = History.checkpoint(p, "old", "user")
      File.write!(Path.join(dir, "box.scad"), "cube(12);\n")
      scene_before = ~s({"version":1,"objects":[],"joints":[]})
      File.write!(Scene.path(p), scene_before)
      parent = self()

      blockers =
        for module <- [Scene, Clay.Assembly] do
          pid =
            start_supervised!(
              {Task,
               fn ->
                 :global.trans(
                   {{module, p.dir}, self()},
                   fn ->
                     send(parent, {:locked, module})
                     receive do: (:release -> :ok)
                   end,
                   [node()]
                 )
               end},
              id: module
            )

          assert_receive {:locked, ^module}, 10_000
          {module, pid}
        end

      start_supervised!({Task, fn -> send(parent, {:restored, History.restore(p, 1)}) end},
        id: :restorer
      )

      scope = c.marker

      # The supervised restore waits for the scene lock before copying any source.
      assert_receive {:trace, ^owner, :receive,
                      {:"$gen_call", {restorer, _}, {:mutation_begin, _, ^scope}}},
                     10_000

      assert_mutation_began(owner, restorer, scope)
      assert File.read!(Path.join(dir, "box.scad")) == "cube(12);\n"
      assert File.read!(Scene.path(p)) == scene_before
      send(Keyword.fetch!(blockers, Scene), :release)

      for _ <- 1..2 do
        assert_receive {:trace, ^owner, :receive,
                        {:"$gen_call", {^restorer, _}, {:mutation_end, _}}},
                       10_000
      end

      assert mutations(owner, scope) == 1, "the render still runs inside the restore"
      send(Keyword.fetch!(blockers, Clay.Assembly), :release)
      assert_receive {:restored, {:ok, _}}, 30_000
      assert mutations(owner, scope) == 0
    end

    @tag :openscad
    @tag spec: ["clay.history.restore_and_undo", "clay.cut_plans.atomic_commit"]
    test "an admitted restore loses its caller and refuses an edit ahead of its scene write", c do
      %{project: p, dir: dir, global: owner, marker: scope} = c
      File.write!(Path.join(dir, "box.scad"), "cube(10);\n")
      assert {:ok, _} = History.checkpoint(p, "Ten", "user")
      File.write!(Path.join(dir, "box.scad"), "cube(29);\n")
      parent = self()

      writer =
        start_supervised!(
          {Task,
           fn ->
             result =
               Scene.change(p, fn scene ->
                 send(parent, :scene_locked)
                 receive do: (:release -> :ok)
                 [box] = scene.objects

                 box = %{
                   box
                   | source: %{"type" => "primitive", "shape" => "box", "size" => [37, 16, 8]}
                 }

                 {:ok, %{scene | objects: [box]}, box}
               end)

             send(parent, {:edited, result})
           end},
          id: :writer
        )

      assert_receive :scene_locked, 10_000
      assert_mutation_began(owner, writer, scope)
      caller = start_supervised!({Task, fn -> History.restore(p, 1) end}, id: :restorer)

      assert_receive {:trace, ^owner, :receive,
                      {:"$gen_call", {restorer, _}, {:mutation_begin, _, ^scope}}},
                     10_000

      assert_mutation_began(owner, restorer, scope)
      assert File.read!(Path.join(dir, "box.scad")) == "cube(29);\n"
      caller_ref = Process.monitor(caller)
      restore_ref = Process.monitor(restorer)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}
      send(writer, :release)
      assert_receive {:edited, {:ok, _}}, 10_000
      assert_receive {:DOWN, ^restore_ref, :process, ^restorer, :normal}, 10_000

      assert File.read!(Path.join(dir, "box.scad")) == "cube(29);\n"
      assert hd(Scene.load(p).objects).source["size"] == [37, 16, 8]
      assert {:ok, _} = Clay.Assembly.render(p, views: false)
      assert hd(Clay.Assembly.manifest(p)["objects"])["bbox"]["size"] == [37.0, 16.0, 8.0]
      refute File.exists?(Project.path(p, "history/restored.json"))
      assert length(History.list(p)) == 1
      assert mutations(owner, scope) == 0
    end

    test "local settings writers stay busy while they wait for the settings lock", c do
      parent = self()

      blocker =
        start_supervised!(
          {Task,
           fn ->
             :global.trans(
               {Settings, self()},
               fn ->
                 send(parent, :settings_locked)
                 receive do: (:release -> :ok)
               end,
               [node()]
             )
           end},
          id: :settings_blocker
        )

      assert_receive :settings_locked, 10_000
      scope = {:local_settings, Path.expand(Settings.file())}

      writers =
        for printer <- ~w(x1c a1mini) do
          writer =
            start_supervised!(
              {Task,
               fn ->
                 send(parent, {:fit, Settings.put_fit(printer, "pla", %{"slip" => 0.3})})
               end},
              id: printer
            )

          assert_mutation_began(c.global, writer, scope)
          writer
        end

      assert mutations(c.global, scope) == length(writers)
      send(blocker, :release)
      for _ <- writers, do: assert_receive({:fit, {:ok, _}}, 10_000)
      assert mutations(c.global, scope) == 0
      assert Settings.fit("x1c", "pla")["slip"] == 0.3
      assert Settings.fit("a1mini", "pla")["slip"] == 0.3
    end

    test "tenant preference, fit, laser and import writes cover the tenant", c do
      scope = Accounts.Scope.for_user(user_fixture())
      file = Settings.file()

      assert :ok = Settings.put_preferences(scope, %{"printer" => "a1mini"})
      assert {:ok, _} = Settings.put_fit(scope, "a1mini", "pla", %{"slip" => 0.3})
      assert :ok = Settings.put_laser(scope, "test-material", %{"kerf" => 0.1})
      File.write!(file, ~s({"version":1,"printer":"x1c"}))
      assert {:ok, :ok} = Settings.import_local!(scope.tenant_id)

      for _ <- 1..4, do: assert_mutation_began(c.global, self(), {:tenant, scope.tenant_id})
      assert mutations(c.global, {:tenant, scope.tenant_id}) == 0

      # Every project listing asks again; an import already done writes and revokes nothing.
      assert {:ok, :ok} = Settings.import_local!(scope.tenant_id)
      caller = self()
      _ = :sys.get_state(c.global)

      refute_received {:trace, _, :receive,
                       {:"$gen_call", {^caller, _}, {:mutation_begin, _, {:tenant, _}}}}
    end
  end

  defp open(c, barrier \\ nil) do
    case Inspections.test_open(
           c.owner,
           c.scope,
           c.project,
           c.source,
           c.session,
           c.bundle,
           barrier: barrier
         ) do
      {:ok, handle, _owner} -> handle
      other -> flunk("synthetic inspection did not open: #{inspect(other)}")
    end
  end

  # Registered, loaded and accepted. A barrier fixture needs each check released.
  defp accept(c, handle, opts \\ []) do
    step = fn action, payload ->
      {:ok, check} = Inspections.check(handle, action, payload, c.options)

      if opts[:held] do
        assert_receive {:cut_plan_barrier, worker, ^check}, 10_000
        send(worker, {:continue, check})
      end

      assert_receive {:cut_plan_checked, ^check, {:ok, state}}, 10_000
      state
    end

    registered = step.(:register, c.descriptor)
    step.(:loaded, acknowledgement(registered))
    step.(:accept, acknowledgement(registered))
  end

  defp checked(c, handle, action, payload) do
    {:ok, check} = Inspections.check(handle, action, payload, c.options)
    assert_receive {:cut_plan_checked, ^check, result}, 10_000
    result
  end

  defp acknowledgement(state),
    do: %{
      "candidate" => state.binding.candidate,
      "pose" => state.binding.pose,
      "patch" => state.binding.patch,
      "generation" => state.generation,
      "assets" => state.required_assets
    }

  defp mutations(owner, scope),
    do: :sys.get_state(owner).mutations |> Enum.count(fn {_, m} -> m.scope == scope end)

  defp assert_mutation_began(owner, caller, scope) do
    assert_receive {:trace, ^owner, :receive,
                    {:"$gen_call", {^caller, _}, {:mutation_begin, _, ^scope}}},
                   10_000
  end

  # A complete synthetic state-machine input. It is never a retained real candidate.
  defp synthetic_bundle do
    hash = String.duplicate("e", 64)
    array = fn name, dtype, shape -> %{"file" => name, "dtype" => dtype, "shape" => shape} end

    patches =
      for i <- 0..1 do
        Map.new(~w(removed host_added connector_added), fn kind ->
          {kind,
           %{
             "empty" => true,
             "vertices" => array.("#{i}_#{kind}_vertices.bin", "<f8", [0, 3]),
             "faces" => array.("#{i}_#{kind}_faces.bin", "<u8", [0, 3])
           }}
        end)
        |> Map.put("connection", i)
      end

    asset = fn file, role, size ->
      %{"file" => file, "role" => role, "sha256" => hash, "size" => size}
    end

    assets =
      [asset.("inputs/source.stl", "rendered-source", 1)] ++
        for(
          i <- 0..1,
          do:
            asset.("outputs/host#{i}.stl", "model-piece", 1)
            |> Map.put("ref", "@cut/0/model-piece/#{i}")
        ) ++
        for(i <- 0..1, do: asset.("geometry/cap_#{i}.bin", "actual-cap", 72)) ++
        for i <- 0..1,
            kind <- ~w(removed host_added connector_added),
            part <- ~w(vertices faces),
            do: asset.("geometry/#{i}_#{kind}_#{part}.bin", "actual-exterior-#{kind}", 0)

    %{
      "id" => hash <> "." <> hash,
      "manifest_sha256" => hash,
      "expires_at" => System.system_time(:second) + 3600,
      "record" => %{
        "fixture" => "synthetic state transitions only",
        "inputs" => %{"object" => %{"sha256" => hash}},
        "effective" => %{"params" => %{"joint" => "press"}},
        "setup" => %{"printer" => "synthetic"},
        "outputs" =>
          for(
            i <- 0..1,
            do: %{
              "role" => "model-piece",
              "ref" => "@cut/0/model-piece/#{i}",
              "output" => %{"file" => "host#{i}.stl"}
            }
          ),
        "connections" => [%{}, %{}],
        "geometry" => %{
          "caps" =>
            for(i <- 0..1, do: %{"triangles" => array.("cap_#{i}.bin", "<f8", [1, 3, 3])}),
          "exterior_patches" => %{"status" => "captured", "connections" => patches}
        }
      },
      "assets" => assets
    }
  end
end
