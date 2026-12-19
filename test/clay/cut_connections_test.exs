defmodule Clay.CutConnectionsTest do
  # Synthetic records pin each rule; the real registered planners then feed retained
  # bundles through CutPlan.lookup/4 into staging.
  # shared: application config bambu_cli, bambu_open, hosted, plugins_dir is global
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

  # The real planners run from a registry copy that has them.
  setup_all do
    original = Application.fetch_env!(:clay, :plugins_dir)
    dir = Path.join(System.tmp_dir!(), "clay-cut-staging-#{System.unique_integer([:positive])}")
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

  @run "20261022-090000-split-ab12"
  @split %{"id" => "split", "title" => "Split"}
  @profile String.duplicate("e", 64)
  @mp0 "@cut/0/model-piece/0"
  @mp1 "@cut/0/model-piece/1"
  @mp2 "@cut/0/model-piece/2"
  @c0 "@cut/0/connector/0"
  @c1 "@cut/1/connector/0"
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
      # Captured observations contain absolute source paths. Each sync test
      # restores fresh files at that original path, preserving bundle identity.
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

  describe "staging a Snap candidate" do
    setup do
      %{scene: scene(), bundle: bundle()}
    end

    test "allocates ids against the scene and resolves only declared identities", c do
      assert {:ok, staged} = CutConnections.stage(c.scene, c.bundle, %{run: @run, plugin: @split})

      assert staged.ids == %{
               @mp0 => "lid",
               @mp1 => "lid_2_2",
               @mp2 => "lid_3",
               @c0 => "lid_key_1_2",
               @c1 => "lid_key_2"
             }

      assert staged.selected == "lid_2_2"
      assert staged.placed["source"] == "lid_src"
      assert staged.placed["added"] == ~w(lid_2_2 lid_3 lid_key_1_2 lid_key_2)

      latches = Enum.filter(staged.scene.joints, &(&1["type"] == "snap"))

      assert Enum.map(latches, &{&1["id"], &1["a"], &1["b"], &1["flex"]["body"]}) == [
               {"lid_key_1_2_to_lid_2", "lid_key_1_2", "lid", "lid_key_1_2"},
               {"lid_key_1_2_to_lid_2_2", "lid_key_1_2", "lid_2_2", "lid_key_1_2"},
               {"lid_key_2_to_lid_2_2", "lid_key_2", "lid_2_2", "lid_key_2"},
               {"lid_key_2_to_lid_3", "lid_key_2", "lid_3", "lid_key_2"}
             ]

      assert staged.placed["joints"] == Enum.map(latches, & &1["id"])
      assert Enum.all?(latches, &(&1["purpose"] == "Key #{@c0} latches here"))
      assert Enum.all?(latches, &(&1["flex"]["repeat"] == false and &1["axis"] == [0, 0, 1]))

      # The plane's Glue contact evidence never becomes a joint of a Snap cut.
      assert Enum.map(staged.scene.joints, & &1["id"]) --
               Enum.map(latches, & &1["id"]) == ["lid_key_1_2_to_lid"]

      piece = Scene.get(staged.scene, "lid_2_2")
      assert piece.name == "Half from #{@mp1}"

      assert piece.source == %{
               "type" => "mesh",
               "file" => ".clay/plugins/runs/#{@run}/out/piece_2.stl"
             }

      assert piece.derived == derived("piece", "model-piece")
      assert piece.print == %{"material" => "petg", "test" => true}

      lid = Scene.get(staged.scene, "lid")
      assert lid.derived == derived("piece", "model-piece")
      assert lid.print == %{"material" => "petg", "plate" => "Top", "rotate" => [180, 0, 0]}

      assert Scene.get(staged.scene, "lid_src").source ==
               c.scene |> Scene.get("lid") |> Map.get(:source)

      assert Scene.get(staged.scene, "screw").holes == %{
               "lid" => "clearance",
               "lid_src" => "clearance"
             }
    end

    test "each connector is one installed part with its spare and its one connection record", c do
      {:ok, staged} = CutConnections.stage(c.scene, c.bundle, %{run: @run, plugin: @split})
      keys = for %Object{derived: %{"cut_role" => "connector"}} = o <- staged.scene.objects, do: o
      assert Enum.map(keys, & &1.id) == ~w(lid_key_1_2 lid_key_2)

      [first, second] = keys
      assert first.role == "part" and first.parent == "lid"
      assert first.transform == %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}
      assert first.print == %{"material" => "pla", "rotate" => [90, 0, 0], "spares" => 1}
      assert second.print == %{"material" => "petg", "rotate" => [0, 90, 0], "spares" => 1}
      assert Object.spares(first) == 1

      connection = first.cut_connection

      assert connection["candidate"] == %{
               "id" => c.bundle["id"],
               "manifest_sha256" => sha("manifest")
             }

      assert connection["run"] == @run and connection["connection"] == 0

      assert connection["hosts"] == [
               %{"id" => "lid", "sha256" => sha("piece_1.stl")},
               %{"id" => "lid_2_2", "sha256" => sha("piece_2.stl")}
             ]

      assert connection["connector_sha256"] == sha("connector_1.stl")

      assert connection["pair_sha256"] ==
               Object.pair_sha256(sha("connector_1.stl"), [sha("piece_1.stl"), sha("piece_2.stl")])

      assert connection["profile"] == %{
               "status" => "development",
               "family" => "h_key",
               "revision" => "development-v1",
               "sha256" => @profile
             }

      assert connection["references"] == %{
               "check" => ".clay/plugins/runs/#{@run}/run.json",
               "repair" => nil
             }

      refute Enum.any?(
               staged.scene.objects,
               &(&1.id != first.id and &1.cut_connection == connection)
             )

      assert Enum.all?(staged.scene.objects -- keys, &is_nil(&1.cut_connection))
    end

    test "the staged scene round-trips through scene JSON unchanged", c do
      {:ok, staged} = CutConnections.stage(c.scene, c.bundle, %{run: @run, plugin: @split})

      loaded =
        staged.scene |> Scene.to_map() |> Jason.encode!() |> Jason.decode!() |> Scene.from_map()

      assert Scene.validate(loaded) == :ok
      assert loaded.objects == staged.scene.objects
      assert loaded.joints == staged.scene.joints
    end

    test "refuses malformed candidate bundles and stages nothing", c do
      for {name, why} <- [
            duplicate_definition: "defines @cut/0/connector/0 more than once",
            reserved_definition: ~s("@piece_2" isn't a model piece or connector reference),
            role_mismatch: ~s("@cut/0/connector/0" isn't a model piece or connector reference),
            unknown_host: "connection 0 names a host that isn't one model piece",
            connector_as_host: "connection 0 names a host that isn't one model piece",
            orphan_connector: "must belong to exactly one connection",
            missing_latch: "connection 0 needs one latch per host",
            latch_to_other_host: "isn't a snap between its connector and a host",
            foreign_flex_body: "isn't a snap between its connector and a host",
            repeating_latch: "isn't a snap between its connector and a host",
            profile_mismatch: "snap profile doesn't match the one it retains",
            missing_bytes: "retains no exact bytes for @cut/0/model-piece/2",
            selected_connector: "selected half isn't one of its model pieces",
            other_input: ~s(input "table" isn't a part of this scene)
          ] do
        assert {:error, reason} =
                 CutConnections.stage(c.scene, refuse(name, c.bundle), %{
                   run: @run,
                   plugin: @split
                 }),
               "expected refusal for #{name}"

        assert reason =~ why,
               "expected #{name} reason to match #{inspect(why)}, got #{inspect(reason)}"
      end
    end

    test "refuses a candidate another plugin made", c do
      assert {:error, "The cut candidate wasn't made by curve_split."} =
               CutConnections.stage(c.scene, c.bundle, %{
                 run: @run,
                 plugin: %{"id" => "curve_split", "title" => "Curve split"}
               })
    end
  end

  describe "staging a Glue candidate" do
    test "keeps Place's ordinary additions and their alias text" do
      assert {:ok, staged} =
               CutConnections.stage(scene(), glue_bundle(), %{run: @run, plugin: @split})

      assert staged.selected == nil
      glue = Enum.find(staged.scene.joints, &(&1["id"] == "lid_joint"))
      assert {glue["a"], glue["b"], glue["purpose"]} == {"lid", "lid_2_2", "Glue lid to lid_2_2"}
      refute Enum.any?(staged.scene.objects, & &1.cut_connection)
    end

    test "numbers model pieces across every cut, so two cuts never share an alias" do
      bundle =
        glue_bundle()
        |> put_in(["record", "outputs", Access.at(2), "ref"], "@cut/1/model-piece/0")
        |> update_in(["assets"], fn assets ->
          Enum.map(
            assets,
            &if(&1["ref"] == @mp2, do: %{&1 | "ref" => "@cut/1/model-piece/0"}, else: &1)
          )
        end)
        |> put_in(
          ["record", "geometry", "placement_evidence", "joints", Access.at(0), "b"],
          "@piece_3"
        )

      assert {:ok, staged} = CutConnections.stage(scene(), bundle, %{run: @run, plugin: @split})
      assert staged.ids["@cut/1/model-piece/0"] == "lid_3"

      assert Map.take(staged.placed["aliases"], ~w(@piece_1 @piece_2 @piece_3)) ==
               %{"@piece_1" => "lid", "@piece_2" => "lid_2_2", "@piece_3" => "lid_3"}

      glue = Enum.find(staged.scene.joints, &(&1["id"] == "lid_joint"))
      assert {glue["a"], glue["b"]} == {"lid", "lid_3"}
    end

    test "a staged piece can be cut again; a connector can't" do
      {:ok, snap} = CutConnections.stage(scene(), bundle(), %{run: @run, plugin: @split})
      again = put_in(glue_bundle(), ["record", "inputs", "object", "id"], "lid_2_2")
      run = "20261022-091500-split-cd34"
      assert {:ok, recut} = CutConnections.stage(snap.scene, again, %{run: run, plugin: @split})
      assert Scene.get(recut.scene, "lid_2_2").derived["cut_role"] == "model-piece"
      refute Map.has_key?(Scene.get(recut.scene, "lid_2_2_src").derived, "cut_role")

      key = put_in(glue_bundle(), ["record", "inputs", "object", "id"], "lid_key_1_2")

      assert {:error, msg} = CutConnections.stage(snap.scene, key, %{run: run, plugin: @split})
      assert msg =~ "lid_key_1_2 is a cut connector"
    end
  end

  describe "scene fields" do
    @describetag spec: "clay.cut_plans.connection_lifecycle"

    setup do
      {:ok, staged} = CutConnections.stage(scene(), bundle(), %{run: @run, plugin: @split})
      %{scene: staged.scene}
    end

    test "print.spares is a whole number >= 0, defaulting to 1 only on a cut connector", c do
      for n <- [0, 2],
          do: assert(:ok == Scene.validate(put(c.scene, "lid_3", :print, %{"spares" => n})))

      for bad <- [true, 1.5, "1", -1] do
        assert {:error, msg} = Scene.validate(put(c.scene, "lid_3", :print, %{"spares" => bad}))
        assert msg =~ "print.spares"
      end

      assert Object.spares(Scene.get(c.scene, "lid_3")) == 0
      key = Scene.get(c.scene, "lid_key_2")
      assert Object.spares(%{key | print: %{"spares" => 0}}) == 0
      assert Object.spares(%{key | print: nil}) == 1
    end

    test "derived.cut_role names a model piece or a connector, on a part", c do
      assert {:error, msg} =
               Scene.validate(put(c.scene, "lid_3", :derived, derived("piece", "key")))

      assert msg =~ "derived.cut_role"
    end

    test "cut_connection refuses malformed fields", c do
      key = Scene.get(c.scene, "lid_key_1_2")

      for {name, why} <- [
            unknown_key: "cut_connection doesn't take copies",
            missing_key: "cut_connection needs references",
            host_not_a_piece: ~s(cut_connection host "lid_key_2" must be a cut model piece),
            host_not_cut: ~s(cut_connection host "lid_2" must be a cut model piece),
            host_twice: "cut_connection.hosts must name each host once",
            bad_host_hash: "cut_connection.hosts entries must be",
            pair_mismatch: "cut_connection.pair_sha256 must fingerprint",
            bad_run: "cut_connection.run must be a run id",
            qualified_profile: "cut_connection.profile must be",
            claimed_process: "cut_connection.process must be",
            escaping_check: "cut_connection.references.check must be null or a path inside",
            absolute_check: "cut_connection.references.check must be null or a path inside",
            other_run_check: "cut_connection.references.check must be null or a path inside",
            bad_candidate: "cut_connection.candidate must be"
          ] do
        scene = put(c.scene, key.id, :cut_connection, malform(name, key.cut_connection))
        assert {:error, msg} = Scene.validate(scene), "expected refusal for #{name}"
        assert msg =~ "lid_key_1_2: " <> why
      end
    end

    test "cut_connection belongs only to a cut connector", c do
      key = Scene.get(c.scene, "lid_key_1_2")

      assert {:error, msg} =
               Scene.validate(put(c.scene, "lid_3", :cut_connection, key.cut_connection))

      assert msg =~ "only a cut connector"
    end

    test "a scene without the new fields loads and saves as before" do
      old = scene()
      assert Scene.validate(old) == :ok
      map = Scene.to_map(old)
      refute Enum.any?(map["objects"], &Map.has_key?(&1, "cut_connection"))
      assert map |> Jason.encode!() |> Jason.decode!() |> Scene.from_map() == old
    end
  end

  describe "allowance refusals" do
    @describetag spec: "clay.cut_plans.owner_choice"
    setup do
      bundle = bundle()

      state = %{
        accepted: true,
        exterior: true,
        synthetic: true,
        binding: %{candidate: Map.take(bundle, ~w(id manifest_sha256))}
      }

      %{allowance_bundle: bundle, inspection: state}
    end

    test "refuses an inspection without accepted exterior changes", c do
      for state <- [
            %{c.inspection | accepted: false},
            %{c.inspection | exterior: false}
          ] do
        assert {:error, "The candidate's exterior changes aren't accepted."} =
                 allowance_from(c.allowance_bundle, state)
      end
    end

    test "refuses an inspection bound to another candidate", c do
      state = put_in(c.inspection, [:binding, :candidate, "id"], "another-candidate")

      assert {:error, "The accepted inspection is of another candidate."} =
               allowance_from(c.allowance_bundle, state)
    end

    test "refuses an untyped connector even with accepted exterior changes", c do
      bundle = put_in(c.allowance_bundle, ["record", "effective", "params", "joint"], "glue")

      assert {:error, "Only a Snap or Press connector can reach past its part."} =
               allowance_from(bundle, c.inspection)
    end

    test "allows development Snap connectors in owner mode with advisory warning, refuses hosted",
         c do
      state = %{c.inspection | synthetic: false}

      bundle =
        put_in(
          c.allowance_bundle,
          ["record", "geometry", "exterior_patches"],
          %{
            "status" => "captured",
            "connections" => [
              %{"connection" => 0, "connector_added" => %{"empty" => true}},
              %{"connection" => 1, "connector_added" => %{"empty" => true}}
            ]
          }
        )

      assert {:ok, %{}} = allowance_from(bundle, state)
      assert [warning] = CutConnections.development_warnings(bundle["record"])
      assert warning =~ "Snap connectors are still in development"

      old_hosted = Application.get_env(:clay, :hosted, false)
      Application.put_env(:clay, :hosted, true)

      try do
        assert {:error, msg} = allowance_from(bundle, state)
        assert msg =~ "still in development"
      after
        Application.put_env(:clay, :hosted, old_hosted)
      end
    end
  end

  # The owner never returns unaccepted or mismatched state. Stub its I/O contract
  # to exercise allowance's defensive refusals without rendering another candidate.
  defp allowance_from(bundle, state) do
    CutConnections.allowance(
      :actor,
      %Project{slug: "allowance", dir: System.tmp_dir!()},
      Map.take(bundle, ~w(id manifest_sha256)),
      lookup: fn _actor, _project, _descriptor, _opts -> {:ok, bundle} end,
      checked_read: fn _actor, _project, _descriptor, _opts -> {:ok, state} end
    )
  end

  describe "real planning callers" do
    @describetag :clay_py
    @describetag timeout: to_timeout(minute: 6)

    setup do
      project_fixture()
    end

    @tag :integration
    test "a curve Snap plan stages its retained bundle and selected half", c do
      figure(c.project, "arm", "shoulder()")
      request = Jason.decode!(python("print(json.dumps(figures.shoulder_request()))"))

      {run, m} =
        plan!(
          c.project,
          "curve_split",
          "arm",
          Map.merge(request, %{"joint" => "snap", "allow_exterior_changes" => true})
        )

      staged = stage!(c, run, m)
      assert_connections(c.project, staged, run)

      [_, second | _] =
        for %{"role" => "model-piece", "ref" => ref} <- staged.record["outputs"], do: ref

      assert staged.selected == staged.ids[second]
      assert staged.record["selected_half"]["ref"] == second
    end

    test "a Glue plan stages as ordinary Place places the same cut", c do
      File.write!(Path.join(c.project.dir, "box.scad"), "cube([20, 20, 10]);\n")
      save(c.project, "box", %{"type" => "scad", "file" => "box.scad"})
      params = %{"connector" => "none", "cuts" => [%{"axis" => "z", "at" => 5}]}
      {run, m} = plan!(c.project, "split", "box", params)
      staged = stage!(c, run, m)
      refute Enum.any?(staged.scene.objects, & &1.cut_connection)

      assert {:ok, ordinary} =
               Run.plan(c.project, %{
                 "plugin" => "split",
                 "inputs" => %{"object" => "box"},
                 "params" => params
               })

      assert {:ok, done} = execute(c.project, ordinary)
      assert shape(staged.scene, run["id"]) == shape(Scene.load(c.project), done["id"])

      assert :ok = Scene.save(c.project, staged.scene)

      assert {:ok, grow} =
               Run.plan(c.project, %{"plugin" => "grow", "inputs" => %{"object" => "box_2"}})

      assert {:ok, _} = execute(c.project, grow)
      scene = Scene.load(c.project)
      assert Scene.get(scene, "box_2").derived["cut_role"] == "model-piece"
      refute Map.has_key?(Scene.get(scene, "box_2_src").derived, "cut_role")
    end

    test "reverting any piece of a split takes the whole split out, unless a later run changed it",
         c do
      File.write!(Path.join(c.project.dir, "box.scad"), "cube([20, 20, 10]);\n")
      save(c.project, "box", %{"type" => "scad", "file" => "box.scad"})
      plain = File.read!(Scene.path(c.project))
      params = %{"connector" => "none", "cuts" => [%{"axis" => "z", "at" => 5}]}

      assert {:ok, split} =
               Run.plan(c.project, %{
                 "plugin" => "split",
                 "inputs" => %{"object" => "box"},
                 "params" => params
               })

      assert {:ok, _} = execute(c.project, split)

      assert {:ok, plan} = Run.plan(c.project, %{"revert" => "box_2"})
      assert {:ok, %{"reverted" => "box"}} = execute(c.project, plan)

      # An ordinary revert gives back source and derived (4.6); the split's print.rotate stays.
      [box] = Scene.load(c.project).objects
      [was] = Scene.from_map(Jason.decode!(plain)).objects
      assert %{box | print: nil} == %{was | print: nil}
      assert Scene.load(c.project).joints == []
    end

    test "only an accepted inspection of this candidate allows its connectors' additions", c do
      c = clone_fixture(c.planned_template)
      descriptor = c.candidate
      owner = start_supervised!({Inspections, name: nil, test_controller: self()})
      options = [server: owner]

      assert {:error,
              %{
                code: "unavailable",
                stage: "owner",
                field: "candidate",
                value: "missing or not accepted",
                bound: "one accepted inspection"
              }} = CutConnections.allowance(c.scope, c.project, descriptor, options)

      {:ok, bundle} = CutPlan.lookup(c.scope, c.project, descriptor)
      session = Inspections.browser_session(Accounts.generate_user_session_token(c.scope.user))
      pose = Object.to_map(Scene.get(Scene.load(c.project), "neck"))
      {:ok, handle, _} = Inspections.test_open(owner, c.scope, c.project, pose, session, bundle)
      registered = checked!(handle, :register, descriptor, options)
      checked!(handle, :loaded, acknowledgement(registered), options)

      assert {:error,
              %{
                code: "unavailable",
                stage: "owner",
                field: "candidate",
                value: "missing or not accepted",
                bound: "one accepted inspection"
              }} = CutConnections.allowance(c.scope, c.project, descriptor, options)

      checked!(handle, :accept, acknowledgement(registered), options)

      forged = Map.put(descriptor, "manifest_sha256", String.duplicate("0", 64))

      assert {:error,
              %{code: "mismatch", reason: "manifest differs from the original descriptor SHA256"}} =
               CutConnections.allowance(c.scope, c.project, forged, options)

      assert {:ok, additions} = CutConnections.allowance(c.scope, c.project, descriptor, options)

      record = bundle["record"]
      file = fn ref -> Enum.find(record["outputs"], &(&1["ref"] == ref))["output"]["file"] end

      expected =
        for patch <- record["geometry"]["exterior_patches"]["connections"],
            not patch["connector_added"]["empty"],
            do: file.(Enum.at(record["connections"], patch["connection"])["connector"])

      assert Enum.sort(Map.keys(additions)) == Enum.sort(expected)

      for {name, %{"sha256" => sha, "min" => lo, "max" => hi}} <- additions do
        assert sha == Enum.find(bundle["assets"], &(&1["file"] == "outputs/" <> name))["sha256"]
        assert Enum.all?(Enum.zip(lo, hi), fn {a, b} -> a <= b end)
      end
    end

    @tag :openscad
    @tag spec: "clay.cut_plans.complete_freshness"
    test "a real inspection carries its plan's notices and refuses a step once a hashed file changed",
         c do
      figure(c.project, "neck", "neck(24)")
      lid = Path.join(c.project.dir, "lid.scad")
      File.write!(lid, "include <BOSL9/std.scad>\ncube(3);\n")

      scad =
        Object.from_map(%{
          "id" => "lid",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "lid.scad"},
          "transform" => %{"translate" => [80, 0, 0]}
        })

      scene = Scene.load(c.project)
      assert :ok = Scene.save(c.project, %{scene | objects: scene.objects ++ [scad]})
      {run, _m} = plan!(c.project, "split", "neck", @neck_snap)
      descriptor = run["candidate"]
      owner = start_supervised!({Inspections, name: nil, test_controller: self()})
      options = [server: owner]

      {:ok, bundle} = CutPlan.lookup(c.scope, c.project, descriptor)
      session = Inspections.browser_session(Accounts.generate_user_session_token(c.scope.user))
      pose = Object.to_map(Scene.get(Scene.load(c.project), "neck"))

      {:ok, handle, _} =
        Inspections.test_open(owner, c.scope, c.project, pose, session, bundle, real: true)

      registered = checked!(handle, :register, descriptor, options)

      assert %{synthetic: false, notices: [%{object: "lid", source: "BOSL9/std.scad"}]} =
               registered

      loaded = checked!(handle, :loaded, acknowledgement(registered), options)
      assert loaded.notices == registered.notices
      assert {:ok, %{notices: notices}} = Inspections.status(handle, options)
      assert notices == registered.notices

      # An edit no covered writer saw: acceptance rehashes, refuses and names the file.
      File.write!(lid, "include <BOSL9/std.scad>\ncube(4);\n")
      {:ok, check} = Inspections.check(handle, :accept, acknowledgement(registered), options)

      assert_receive {:cut_plan_checked, ^check,
                      {:error,
                       %{
                         code: "stale",
                         stage: "freshness",
                         reasons: [%{field: "file", value: "lid.scad"}]
                       }}},
                     60_000

      assert {:ok, %{registered: false, accepted: false, notices: []}} =
               Inspections.status(handle, options)
    end

    test "a cut plan the gate refuses keeps its candidate for inspection only", c do
      registry = Application.fetch_env!(:clay, :plugins_dir)
      strict = registry <> "-strict"
      File.cp_r!(registry, strict)
      manifest = Path.join([strict, "split", "manifest.json"])

      File.write!(
        manifest,
        manifest
        |> File.read!()
        |> Jason.decode!()
        |> put_in(["limits", "max_triangles"], 1)
        |> Jason.encode!()
      )

      Application.put_env(:clay, :plugins_dir, strict)
      Clay.Plugins.Registry.reload()

      on_exit(fn ->
        Application.put_env(:clay, :plugins_dir, registry)
        Clay.Plugins.Registry.reload()
        File.rm_rf!(strict)
      end)

      figure(c.project, "neck", "neck(24)")
      before = File.read!(Scene.path(c.project))

      assert {:ok, plan} =
               Run.plan(c.project, %{
                 "plugin" => "split",
                 "inputs" => %{"object" => "neck"},
                 "params" => @neck_snap,
                 "plan" => true
               })

      assert {:error, msg} = execute(c.project, plan)
      assert msg =~ "triangles, more than 1"
      [run] = Runs.list(c.project)
      assert run["status"] == "rejected"
      assert run["candidate"]["inspection_only"] and run["candidate"]["bundle_valid"]
      assert %{"ready" => false} = run["data"]["connector_development"]
      assert run["admission"] == []
      assert {:ok, display} = CutPlan.display(c.scope, c.project, run["candidate"])
      assert display["inspection_only"]
      assert File.read!(Scene.path(c.project)) == before
    end
  end

  describe "the connector growth gate" do
    @describetag :clay_py
    @describetag spec: "clay.cut_plans.owner_choice"

    setup do
      dir = Path.join(System.tmp_dir!(), "clay-cut-gate-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      box(dir, "piece_1.stl", [0, 0, 0], [10, 10, 10])
      box(dir, "connector_1.stl", [2, 2, 8], [4, 4, 13])
      %{dir: dir, sha: Clay.Plugins.Runs.sha256(Path.join(dir, "connector_1.stl"))}
    end

    test "refuses a connector past the box, saying what it measured", c do
      assert {:error, msg, finding} = gate(c, findings: true)
      assert msg =~ "connector_1.stl reaches 2.0 mm past lid's box"

      assert finding == %{
               "code" => "source_growth",
               "file" => "connector_1.stl",
               "reach_mm" => 2.0,
               "allowed_mm" => 1
             }

      assert {:error, ^msg} = gate(c, [])
    end

    test "a run lets a connector into the exact addition its owner accepted", c do
      assert {:ok, _numbers, warnings} = gate(c, connectors: addition(c.sha, [4, 4, 13]))
      assert Enum.any?(warnings, &(&1 =~ "inside the addition its owner accepted"))
    end

    test "a plan, another input, other bytes, a smaller addition or a grown piece refuse", c do
      for opts <- [
            [connectors: addition(c.sha, [4, 4, 13]), mode: "plan"],
            [connectors: addition(c.sha, [4, 4, 13]), input: sha("other")],
            [connectors: addition(String.duplicate("0", 64), [4, 4, 13])],
            [connectors: addition(c.sha, [4, 4, 12])]
          ] do
        assert {:error, msg} = gate(c, opts)
        assert msg =~ "connector_1.stl reaches"
      end

      box(c.dir, "piece_1.stl", [0, 0, 0], [10, 10, 12])
      assert {:error, msg} = gate(c, connectors: addition(c.sha, [4, 4, 13]))
      assert msg =~ "piece_1.stl reaches"
    end
  end

  defp gate(c, opts) do
    m = %{
      "id" => "split",
      "kind" => "split",
      "limits" => %{"max_triangles" => 1000, "max_growth_mm" => 1},
      "outputs" => [
        %{"name" => "piece", "type" => "mesh"},
        %{"name" => "connector", "type" => "mesh"}
      ]
    }

    result = %{
      "summary" => "Cut lid.",
      "outputs" => [
        %{"name" => "piece", "type" => "mesh", "file" => "piece_1.stl"},
        %{"name" => "connector", "type" => "mesh", "file" => "connector_1.stl"}
      ]
    }

    input = %{
      "id" => "lid",
      "role" => "part",
      "sha256" => Keyword.get(opts, :input, sha("lid")),
      "bbox" => %{"min" => [0, 0, 0], "max" => [10, 10, 10]}
    }

    Clay.Plugins.Check.check(m, result, c.dir, input, Keyword.delete(opts, :input))
  end

  defp addition(sha, hi),
    do: %{
      "connector_1.stl" => %{
        "sha256" => sha,
        "input_sha256" => sha("lid"),
        "min" => [2, 2, 10],
        "max" => hi
      }
    }

  # A closed box as ASCII STL, every face wound outward.
  defp box(dir, file, [x0, y0, z0], [x1, y1, z1]) do
    v = for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1], do: [x, y, z]
    at = &Enum.at(v, &1)

    faces = [
      [0, 1, 3],
      [0, 3, 2],
      [4, 6, 7],
      [4, 7, 5],
      [0, 4, 5],
      [0, 5, 1],
      [2, 3, 7],
      [2, 7, 6],
      [0, 2, 6],
      [0, 6, 4],
      [1, 5, 7],
      [1, 7, 3]
    ]

    facets =
      for [a, b, c] <- faces do
        points = Enum.map_join([a, b, c], "\n", fn i -> "vertex #{Enum.join(at.(i), " ")}" end)
        "facet normal 0 0 0\nouter loop\n#{points}\nendloop\nendfacet"
      end

    File.write!(Path.join(dir, file), "solid box\n#{Enum.join(facets, "\n")}\nendsolid box\n")
  end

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
  defp stage!(c, run, m) do
    before = File.read!(Scene.path(c.project))
    history = History.list(c.project)
    assert {:ok, bundle} = CutPlan.lookup(c.scope, c.project, run["candidate"])

    assert {:ok, staged} =
             CutConnections.stage(Scene.load(c.project), bundle, %{run: run["id"], plugin: m})

    assert File.read!(Scene.path(c.project)) == before
    assert History.list(c.project) == history
    refute get_in(bundle, ["record", "result", "data", "connector_development", "ready"])
    Map.put(staged, :record, bundle["record"])
  end

  # Every retained connection: its key latches into each of its hosts, every hash is the
  # one the run placed, and the key's print rotation is the producer's.
  defp assert_connections(project, staged, run) do
    out = &Runs.sha256(Path.join([Runs.dir(project, run["id"]), "out", &1]))
    connections = staged.record["connections"]
    assert connections != []

    for connection <- connections do
      key = Scene.get(staged.scene, staged.ids[connection["connector"]])
      hosts = Enum.map(connection["hosts"], &staged.ids[&1])
      record = Enum.find(staged.record["outputs"], &(&1["ref"] == connection["connector"]))
      assert key.print["rotate"] == record["output"]["print"]["rotate"]
      assert key.print["spares"] == 1
      assert Enum.map(key.cut_connection["hosts"], & &1["id"]) == hosts
      assert key.cut_connection["connector_sha256"] == out.(record["output"]["file"])

      for %{"id" => id, "sha256" => sha} <- key.cut_connection["hosts"] do
        assert sha == out.(Path.basename(Scene.get(staged.scene, id).source["file"]))
      end

      latches = Enum.filter(staged.scene.joints, &(&1["a"] == key.id))
      assert Enum.map(latches, & &1["b"]) == hosts

      for {latch, retained} <- Enum.zip(latches, connection["relations"]) do
        assert latch["type"] == "snap" and latch["flex"]["body"] == key.id
        assert latch["flex"]["repeat"] == false

        assert {latch["axis"], latch["flex"]["bend"]} ==
                 {retained["axis"], retained["flex"]["bend"]}

        assert latch["purpose"] == retained["purpose"]
      end
    end
  end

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
  defp shape(scene, run) do
    objects =
      for o <- scene.objects do
        {o.id, o.role, o.name, o.parent, o.transform, o.color, o.print, o.visible,
         o.source["file"] && String.replace(o.source["file"], run, "RUN"),
         o.derived && Map.drop(o.derived, ~w(run cut_role))}
      end

    {objects, scene.joints}
  end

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

  defp python(line, arg \\ "") do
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

  ## Fixtures

  defp scene do
    Scene.from_map(%{
      "version" => 1,
      "objects" => [
        %{
          "id" => "lid",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "lid.scad"},
          "print" => %{"material" => "petg", "plate" => "A"}
        },
        %{
          "id" => "lid_2",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "lid.scad"}
        },
        %{
          "id" => "lid_key_1",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "lid.scad"}
        },
        %{
          "id" => "screw",
          "role" => "hardware",
          "source" => %{"type" => "hardware", "item" => "m3_shcs", "length" => 12},
          "parent" => "lid",
          "holes" => %{"lid" => "clearance"}
        },
        %{
          "id" => "table",
          "role" => "context",
          "source" => %{"type" => "scad", "file" => "lid.scad"}
        }
      ],
      "joints" => [
        %{
          "id" => "lid_key_1_2_to_lid",
          "type" => "glue",
          "a" => "lid_2",
          "b" => "lid",
          "purpose" => "Glued earlier"
        }
      ]
    })
  end

  defp bundle do
    latch = fn key, host ->
      %{
        "type" => "snap",
        "a" => key,
        "b" => host,
        "axis" => [0, 0, 1],
        "flex" => %{
          "body" => key,
          "kind" => "cantilever",
          "axis" => [0, 1, 0],
          "bend" => [1, 0, 0],
          "repeat" => false
        },
        "purpose" => "Key #{@c0} latches here"
      }
    end

    outputs = [
      {"piece", "model-piece", @mp0, "piece_1.stl",
       %{"print" => %{"rotate" => [180, 0, 0], "plate" => "Top"}}},
      {"piece", "model-piece", @mp1, "piece_2.stl",
       %{"label" => "Half from #{@mp1}", "print" => %{"test" => true, "orientation" => "x"}}},
      {"piece", "model-piece", @mp2, "piece_3.stl", %{}},
      {"connector", "connector", @c0, "connector_1.stl",
       %{"print" => %{"rotate" => [90, 0, 0], "material" => "pla"}}},
      {"connector", "connector", @c1, "connector_2.stl", %{"print" => %{"rotate" => [0, 90, 0]}}}
    ]

    rows =
      for {{name, role, ref, file, extra}, i} <- Enum.with_index(outputs),
          do: %{
            "index" => i,
            "role" => role,
            "ref" => ref,
            "output" => Map.merge(%{"name" => name, "type" => "mesh", "file" => file}, extra)
          }

    assets =
      for(
        {_, role, ref, file, _} <- outputs,
        do: %{
          "file" => "outputs/" <> file,
          "role" => role,
          "ref" => ref,
          "sha256" => sha(file),
          "size" => 1
        }
      ) ++
        [
          %{
            "file" => "profile/selected.json",
            "role" => "profile",
            "sha256" => @profile,
            "size" => 1
          }
        ]

    %{
      "id" => String.duplicate("a", 64) <> "." <> String.duplicate("b", 64),
      "manifest_sha256" => sha("manifest"),
      "assets" => assets,
      "record" => %{
        "producer" => %{"id" => "split", "version" => "1"},
        "inputs" => %{"object" => %{"id" => "lid"}},
        "effective" => %{"params" => %{"joint" => "snap"}},
        "outputs" =>
          rows ++
            [
              %{
                "index" => 5,
                "role" => "preview",
                "ref" => nil,
                "output" => %{"name" => "preview", "type" => "image", "file" => "plan.png"}
              }
            ],
        "connections" => [
          %{
            "index" => 0,
            "hosts" => [@mp0, @mp1],
            "connector" => @c0,
            "cap" => 0,
            "relations" => [latch.(@c0, @mp0), latch.(@c0, @mp1)]
          },
          %{
            "index" => 1,
            "hosts" => [@mp1, @mp2],
            "connector" => @c1,
            "cap" => 1,
            "relations" => [latch.(@c1, @mp1), latch.(@c1, @mp2)]
          }
        ],
        "selected_half" => %{"status" => "captured", "ref" => @mp1},
        "result" => %{
          "data" => %{
            "connector_development" => %{
              "joint" => "snap",
              "profile" => "h_key",
              "profile_revision" => "development-v1",
              "profile_sha256" => @profile
            }
          }
        },
        "geometry" => %{
          "placement_evidence" => %{
            "joints" => [
              %{
                "type" => "glue",
                "a" => "@piece_1",
                "b" => "@piece_2",
                "purpose" => "Glue @piece_1 to @piece_2"
              }
            ]
          }
        }
      }
    }
  end

  defp glue_bundle do
    bundle()
    |> put_in(["record", "effective", "params", "joint"], "glue")
    |> update_in(
      ["record", "outputs"],
      &Enum.reject(&1, fn row -> row["role"] == "connector" end)
    )
    |> put_in(["record", "connections"], [
      %{"index" => 0, "hosts" => [@mp0, @mp1], "connector" => nil, "cap" => 0, "relations" => []}
    ])
    |> put_in(["record", "selected_half"], %{"status" => "not_applicable", "reason" => "plane"})
  end

  defp refuse(:duplicate_definition, b), do: output(b, 4, ["ref"], @c0)
  defp refuse(:reserved_definition, b), do: output(b, 1, ["ref"], "@piece_2")
  defp refuse(:role_mismatch, b), do: output(b, 3, ["role"], "model-piece")
  defp refuse(:unknown_host, b), do: connection(b, 0, ["hosts"], [@mp0, "@cut/0/model-piece/7"])
  defp refuse(:connector_as_host, b), do: connection(b, 0, ["hosts"], [@mp0, @c1])

  defp refuse(:orphan_connector, b),
    do: update_in(b, ["record", "connections"], fn [row | _] -> [row] end)

  defp refuse(:missing_latch, b),
    do: update_in(b, ["record", "connections", Access.at(0), "relations"], &Enum.take(&1, 1))

  defp refuse(:latch_to_other_host, b), do: relation(b, 0, 1, ["b"], @mp2)
  defp refuse(:foreign_flex_body, b), do: relation(b, 0, 0, ["flex", "body"], @mp0)
  defp refuse(:repeating_latch, b), do: relation(b, 0, 0, ["flex", "repeat"], true)

  defp refuse(:profile_mismatch, b),
    do:
      put_in(b, ["record", "result", "data", "connector_development", "profile_sha256"], sha("x"))

  defp refuse(:missing_bytes, b),
    do: update_in(b, ["assets"], &Enum.reject(&1, fn a -> a["file"] == "outputs/piece_3.stl" end))

  defp refuse(:selected_connector, b), do: put_in(b, ["record", "selected_half", "ref"], @c0)
  defp refuse(:other_input, b), do: put_in(b, ["record", "inputs", "object", "id"], "table")

  defp malform(:unknown_key, c), do: Map.put(c, "copies", 2)
  defp malform(:missing_key, c), do: Map.delete(c, "references")
  defp malform(:host_not_a_piece, c), do: put_in(c, ["hosts", Access.at(1), "id"], "lid_key_2")
  defp malform(:host_twice, c), do: put_in(c, ["hosts", Access.at(1), "id"], "lid")
  defp malform(:host_not_cut, c), do: put_in(c, ["hosts", Access.at(1), "id"], "lid_2")
  defp malform(:bad_host_hash, c), do: put_in(c, ["hosts", Access.at(0), "sha256"], "abc")
  defp malform(:pair_mismatch, c), do: Map.put(c, "pair_sha256", sha("x"))
  defp malform(:bad_run, c), do: Map.put(c, "run", "x#{@run}")
  defp malform(:qualified_profile, c), do: put_in(c, ["profile", "status"], "qualified")

  defp malform(:claimed_process, c),
    do: Map.put(c, "process", %{"status" => "qualified", "reason" => "x"})

  defp malform(:escaping_check, c),
    do: put_in(c, ["references", "check"], ".clay/plugins/runs/#{@run}/../x/run.json")

  defp malform(:absolute_check, c), do: put_in(c, ["references", "check"], "/etc/passwd")

  defp malform(:other_run_check, c),
    do:
      put_in(
        c,
        ["references", "check"],
        ".clay/plugins/runs/20261022-090000-split-ffff/run.json"
      )

  defp malform(:bad_candidate, c), do: put_in(c, ["candidate", "id"], "abc")

  defp output(bundle, i, path, value),
    do: put_in(bundle, ["record", "outputs", Access.at(i) | path], value)

  defp connection(bundle, i, path, value),
    do: put_in(bundle, ["record", "connections", Access.at(i) | path], value)

  defp relation(bundle, i, j, path, value),
    do:
      put_in(
        bundle,
        ["record", "connections", Access.at(i), "relations", Access.at(j) | path],
        value
      )

  defp put(scene, id, field, value),
    do: %{
      scene
      | objects:
          Enum.map(scene.objects, &if(&1.id == id, do: Map.put(&1, field, value), else: &1))
    }

  defp derived(output, role),
    do: %{
      "from" => "lid_src",
      "plugin" => "split",
      "run" => @run,
      "output" => output,
      "cut_role" => role
    }

  defp sha(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
