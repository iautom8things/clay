defmodule Clay.CutPlanTest do
  # shared: application config hosted, plugins_dir, role is global
  use Clay.DataCase, async: false
  alias Clay.Projects.Record

  @moduletag area: :geometry

  import Clay.AccountsFixtures
  alias Clay.{CutPlan, History, Project, Projects, Scene}
  alias Clay.Plugins.{Registry, Run, Runs}

  @moduletag :clay_py
  @moduletag spec: "clay.cut_plans.immutable_bundle"
  @moduletag timeout: to_timeout(minute: 3)
  @handoff_window 5_000

  setup_all do
    original = Application.fetch_env!(:clay, :plugins_dir)

    registry =
      Path.join(
        System.tmp_dir!(),
        "clay-cut-transport-registry-#{System.unique_integer([:positive])}"
      )

    File.cp_r!(original, registry)
    File.cp_r!(Path.expand("plugins/split"), Path.join(registry, "split"))
    Application.put_env(:clay, :plugins_dir, registry)
    Registry.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, original)
      Registry.reload()
      File.rm_rf!(registry)
    end)

    :ok
  end

  setup do
    %{scope: scope, project: project} = project_fixture()
    %{scope: scope, project: project}
  end

  defp project_fixture(scope \\ user_scope_fixture()) do
    slug = "cut_transport_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), slug)
    {:ok, project} = Clay.Projects.create(scope, "Cut transport", workspace: dir)
    File.rm!(Path.join(project.dir, project.main))
    project = Clay.Projects.update(project, main: "box.scad")

    on_exit(fn ->
      History.settle()
      File.rm_rf!(dir)
    end)

    %{scope: scope, project: project}
  end

  @tag :openscad
  test "real registered plane bytes survive run deletion and exact CLI lookup/copy", context do
    %{scope: scope, project: project} = context
    File.write!(Path.join(project.dir, "box.scad"), "cube([20, 20, 10]);\n")

    scene =
      Scene.from_map(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "box",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "box.scad"}
          }
        ]
      })

    assert :ok = Scene.save(project, scene)
    scene_before = File.read!(Scene.path(project))

    submitted = %{
      "plugin" => "split",
      "inputs" => %{"object" => "box"},
      "params" => %{"connector" => "none", "cuts" => [%{"axis" => "z", "at" => 5}]},
      "plan" => true
    }

    assert {:ok, plan} = Run.plan(project, submitted)
    assert {:ok, run} = Run.execute(project, plan, source: :agent)
    descriptor = run["candidate"]
    raw = File.read!(Path.join(descriptor["dir"], "bundle.json"))
    manifest = Jason.decode!(raw)
    original = files(descriptor)
    assert descriptor["capture_status"] == "unavailable"
    assert run["data"]["joint"] == "glue"
    request = File.read!(Path.join(Runs.dir(project, run["id"]), "request.json"))
    evidence("real-run", submitted, descriptor, raw, request, original)
    File.rm_rf!(Runs.dir(project, run["id"]))

    assert {:ok, found} = CutPlan.lookup(scope, project, Map.put(descriptor, "dir", "/untrusted"))
    assert found["historical"] and found["bundle_valid"]

    for field <- ~w(record capture dependencies assets),
        do: assert(found[field] == manifest[field])

    assert found["capture"]["items"]["coherent_snapshot"]["status"] == "unavailable"
    assert found["capture"]["items"]["settings_generation"]["status"] == "unavailable"
    assert {:ok, display} = CutPlan.display(scope, project, descriptor)
    assert display["inspection_only"] and display["inspection_required_assets"] != []

    assert Enum.all?(display["inspection_required_assets"], fn required ->
             Enum.any?(manifest["assets"], &(Map.take(&1, ~w(file sha256)) == required))
           end)

    assert {:ok, copied} = CutPlan.copy(scope, project, descriptor)
    assert File.read!(Path.join(copied["dir"], "bundle.json")) == raw
    assert files(copied) == original
    assert copied["manifest_sha256"] == descriptor["manifest_sha256"]
    assert Path.dirname(copied["dir"]) == copied["copy_root"]
    assert File.read!(Scene.path(project)) == scene_before
    refute File.exists?(Runs.dir(project, run["id"]))
    assert File.ls!(Project.path(project, "cut_candidates/attempts")) == []
    assert stages(project) == []
    File.rm_rf!(copied["copy_root"])
    assert copies(project) == []
  end

  test "large exact semantic metadata crosses real CLI with development refusal intact", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project, %{"padding" => String.duplicate("x", 1024 * 1024 + 73)})
    raw = File.read!(Path.join(descriptor["dir"], "bundle.json"))
    assert byte_size(raw) > 1024 * 1024 and byte_size(raw) <= 16 * 1024 * 1024
    assert {:ok, found} = CutPlan.lookup(scope, project, descriptor)
    assert found["record"]["padding"] == String.duplicate("x", 1024 * 1024 + 73)
    assert found["record"]["requested_joint"] == "press"

    assert found["record"]["admission"] == %{
             "ready" => false,
             "production_apply" => false,
             "complete" => false,
             "require_plan" => true
           }

    assert found["capture"]["reasons"] == ["synthetic transport only"]
    assert {:ok, copied} = CutPlan.copy(scope, project, descriptor)
    assert File.read!(Path.join(copied["dir"], "bundle.json")) == raw
    assert files(copied) == files(descriptor)
    assert stages(project) == []
    File.rm_rf!(copied["copy_root"])
  end

  test "supported historical actors get no browser or accepted state", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)

    actors = [
      scope,
      %Clay.Sessions.Session{
        tenant_id: project.tenant_id,
        project_id: project.id,
        state: :active
      },
      %Clay.MCP.LocalActor{tenant_id: project.tenant_id, project_id: project.id}
    ]

    for actor <- actors do
      assert {:ok, found} = CutPlan.lookup(actor, project, descriptor)
      assert found["historical"] and found["capture_status"] == "unavailable"

      refute Enum.any?(
               ~w(owner loaded accepted fresh ready production_apply complete),
               &Map.has_key?(found, &1)
             )
    end

    assert {:error, :forbidden} =
             CutPlan.lookup(
               %Clay.Sessions.Session{
                 tenant_id: project.tenant_id,
                 project_id: project.id,
                 state: :stopped
               },
               project,
               descriptor
             )
  end

  test "unauthorized or forged project roots fail before stages or CLI", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    other = project_fixture()
    assert {:error, :forbidden} = CutPlan.lookup(nil, project, descriptor)
    assert {:error, :forbidden} = CutPlan.lookup(other.scope, project, descriptor)
    assert {:error, :forbidden} = CutPlan.lookup(scope, other.project, descriptor)
    forged = %{project | dir: other.project.dir}
    assert {:error, :forbidden} = CutPlan.copy(scope, forged, descriptor)
    assert stages(project) == [] and copies(project) == []
    refute File.exists?(Project.path(other.project, "cut_candidates"))
    Repo.delete_all(from r in Record, where: r.id == ^project.id)
    assert {:error, :forbidden} = CutPlan.lookup(scope, project, descriptor)
    refute Repo.exists?(from r in Record, where: r.id == ^project.id)
  end

  test "canonical OS ancestor aliases work while linked project roots refuse", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    assert {:ok, root} = Projects.safe_path(project, ".")
    assert {:ok, found} = CutPlan.lookup(scope, %{project | dir: root}, descriptor)

    assert found["dir"] ==
             Path.join([
               root,
               ".clay/cut_candidates/bundles",
               hd(String.split(descriptor["id"], "."))
             ])

    link = project.dir <> "-link"
    File.ln_s!(project.dir, link)
    on_exit(fn -> File.rm(link) end)
    assert {:error, :forbidden} = CutPlan.lookup(scope, %{project | dir: link}, descriptor)
  end

  test "original identity, cross-project keys and canonical lifetime bytes refuse unchanged", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    original = File.read!(Path.join(descriptor["dir"], "bundle.json"))

    for bad <- [
          %{},
          Map.delete(descriptor, "manifest_sha256"),
          Map.put(descriptor, "id", String.duplicate("0", 64))
        ] do
      assert {:error, %{code: "invalid_record"}} = CutPlan.lookup(scope, project, bad)
    end

    assert {:error, %{code: "mismatch"}} =
             CutPlan.lookup(
               scope,
               project,
               Map.put(descriptor, "manifest_sha256", String.duplicate("0", 64))
             )

    [content, _] = String.split(descriptor["id"], ".")

    assert {:error, %{code: "mismatch"}} =
             CutPlan.lookup(
               scope,
               project,
               Map.put(descriptor, "id", content <> "." <> String.duplicate("0", 64))
             )

    other = project_fixture(scope)
    foreign = fixture(other.project)
    assert {:error, %{code: "missing"}} = CutPlan.lookup(scope, project, foreign)
    assert {:error, %{code: "missing"}} = CutPlan.lookup(scope, other.project, descriptor)
    filename = Path.join(descriptor["dir"], "bundle.json")

    for tampered <- [
          original <> "\n",
          canonical(
            Map.put(Jason.decode!(original), "expires_at", System.system_time(:second) + 7200)
          )
        ] do
      File.write!(filename, tampered)
      assert {:error, %{code: "mismatch"}} = CutPlan.lookup(scope, project, descriptor)
      assert File.read!(filename) == tampered
    end

    File.write!(filename, "{malformed JSON")
    assert {:error, %{code: "invalid_json"}} = CutPlan.lookup(scope, project, descriptor)
    File.write!(filename, original)
    File.write!(Path.join(descriptor["dir"], "outputs/piece.stl"), "tampered")
    assert {:error, %{code: "hash_mismatch"}} = CutPlan.copy(scope, project, descriptor)
    assert stages(project) == [] and copies(project) == []
    assert File.read!(filename) == original
  end

  test "expired and unsupported stored manifests refuse without identity repair", %{
    scope: scope,
    project: project
  } do
    for opts <- [[expires: System.system_time(:second) - 1], [version: 1]] do
      descriptor = fixture(project, %{"case" => inspect(opts)}, opts)
      before = File.read!(Path.join(descriptor["dir"], "bundle.json"))
      expected = if opts[:version], do: "unsupported_version", else: "expired"
      assert {:error, %{code: ^expected}} = CutPlan.lookup(scope, project, descriptor)
      assert File.read!(Path.join(descriptor["dir"], "bundle.json")) == before
    end

    expires = System.system_time(:second) + div(@handoff_window, 1000)
    descriptor = fixture(project, %{"case" => "handoff-expiry"}, expires: expires)

    result =
      handoff(
        project,
        fn cancelled? -> CutPlan.lookup(scope, project, descriptor, cancelled?: cancelled?) end,
        fn _ ->
          wait_past(expires * 1000, :system)
        end
      )

    assert {:error, %{code: "expired"}} = result
    assert stages(project) == []
  end

  test "unsafe retained store refuses and preserves the linked outside directory", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    store = Project.path(project, "cut_candidates/bundles")
    outside = store <> "-outside"
    File.rename!(store, outside)
    File.ln_s!(outside, store)
    assert {:error, %{code: "unsafe_path"}} = CutPlan.lookup(scope, project, descriptor)

    assert File.regular?(
             Path.join([outside, hd(String.split(descriptor["id"], ".")), "bundle.json"])
           )

    assert stages(project) == []
  end

  test "hosted control and worker refuse before filesystem work", %{
    scope: scope,
    project: project
  } do
    hosted = Application.fetch_env(:clay, :hosted)
    role = Application.fetch_env(:clay, :role)

    on_exit(fn ->
      restore(:hosted, hosted)
      restore(:role, role)
    end)

    for current_role <- [:control, :worker] do
      Application.put_env(:clay, :hosted, true)
      Application.put_env(:clay, :role, current_role)
      assert {:error, "not available in hosted Clay"} = CutPlan.copy(scope, project, %{})
      refute File.exists?(Project.path(project, "cut_candidates"))
    end
  end

  test "returned cancellation and an exhausted original deadline clean owned stages", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    original = files(descriptor)
    assert {:error, %{code: "deadline"}} = CutPlan.lookup(scope, project, descriptor, timeout: 0)

    cancelled? = fn ->
      stages(project) |> Enum.any?(&completed_metadata?(Path.join(&1, "manifest.json")))
    end

    assert {:error, %{code: "cancelled"}} =
             CutPlan.copy(scope, project, descriptor, cancelled?: cancelled?)

    assert stages(project) == [] and copies(project) == [] and files(descriptor) == original

    started = System.monotonic_time(:millisecond)

    result =
      handoff(
        project,
        fn cancelled? ->
          CutPlan.copy(scope, project, descriptor,
            cancelled?: cancelled?,
            timeout: @handoff_window
          )
        end,
        fn _ ->
          wait_past(started + @handoff_window, :monotonic)
        end
      )

    assert {:error, %{code: "deadline"}} = result
    assert stages(project) == [] and copies(project) == [] and files(descriptor) == original

    raising? = fn ->
      if Enum.any?(stages(project), &completed_metadata?(Path.join(&1, "manifest.json"))),
        do: raise("caller cancelled with an exception"),
        else: false
    end

    assert_raise RuntimeError, "caller cancelled with an exception", fn ->
      CutPlan.copy(scope, project, descriptor, cancelled?: raising?)
    end

    assert stages(project) == [] and copies(project) == [] and files(descriptor) == original
    assert Clay.Process.os_pids() == []
  end

  test "handoff rejects read, linked, oversized and changed semantic files", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    raw = File.read!(Path.join(descriptor["dir"], "bundle.json"))
    outside = Path.join(project.dir, "pre-existing")
    File.write!(outside, "untouched")

    for mutation <- [:missing, :symlink, :oversize, :hash, :decode] do
      result =
        handoff(
          project,
          fn cancelled? -> CutPlan.copy(scope, project, descriptor, cancelled?: cancelled?) end,
          fn metadata ->
            case mutation do
              :missing ->
                File.rm!(metadata)

              :symlink ->
                File.rm!(metadata)
                File.ln_s!(outside, metadata)

              :oversize ->
                File.write!(metadata, String.duplicate("x", 16 * 1024 * 1024 + 1))

              :hash ->
                File.write!(metadata, raw <> " ")

              :decode ->
                File.write!(metadata, "{malformed JSON")
            end
          end
        )

      assert {:error, %{code: "metadata"}} = result
      assert stages(project) == [] and copies(project) == []
      assert File.read!(outside) == "untouched"
      assert File.read!(Path.join(descriptor["dir"], "bundle.json")) == raw
    end
  end

  test "revoked permission and a changed persisted root refuse before return", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    moved = project_fixture(scope).project
    Repo.delete_all(from r in Record, where: r.id == ^moved.id)

    result =
      handoff(
        project,
        fn cancelled? -> CutPlan.copy(scope, project, descriptor, cancelled?: cancelled?) end,
        fn _ ->
          Repo.update_all(from(r in Record, where: r.id == ^project.id), set: [dir: moved.dir])
        end
      )

    assert {:error, :forbidden} = result
    assert {:error, :forbidden} = CutPlan.lookup(scope, project, descriptor)
    Repo.update_all(from(r in Record, where: r.id == ^project.id), set: [dir: project.dir])

    result =
      handoff(
        project,
        fn cancelled? -> CutPlan.lookup(scope, project, descriptor, cancelled?: cancelled?) end,
        fn _ -> Repo.delete_all(from r in Record, where: r.id == ^project.id) end
      )

    assert {:error, :forbidden} = result
    assert stages(project) == [] and copies(project) == []
  end

  test "exclusive metadata allocation refuses an existing leaf without opening it", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    outside = Path.join(project.dir, "metadata-sentinel")
    File.write!(outside, "preserved")

    cancelled? = fn ->
      if not Process.get(:metadata_collision, false) do
        case stages(project) do
          [dir] ->
            Process.put(:metadata_collision, true)
            File.ln!(outside, Path.join(dir, "manifest.json"))

          [] ->
            :ok
        end
      end

      false
    end

    assert {:error, %{code: "metadata"}} =
             CutPlan.lookup(scope, project, descriptor, cancelled?: cancelled?)

    assert File.read!(outside) == "preserved" and stages(project) == []
    assert Clay.Process.os_pids() == []
  end

  test "copy refuses a displaced allocation and preserves foreign replacements", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    raw = File.read!(Path.join(descriptor["dir"], "bundle.json"))

    for replacement <- [:symlink, :directory, :missing] do
      foreign = Path.join(project.dir, "foreign-#{replacement}")
      File.mkdir_p!(foreign)
      File.write!(Path.join(foreign, "sentinel"), "foreign remains")
      displaced = Path.join(project.dir, "displaced-#{replacement}")

      result =
        handoff(
          project,
          fn cancelled? -> CutPlan.copy(scope, project, descriptor, cancelled?: cancelled?) end,
          fn _ ->
            [copied] = copies(project)
            File.rename!(copied, displaced)

            case replacement do
              :symlink ->
                File.ln_s!(foreign, copied)

              :directory ->
                File.mkdir!(copied)
                File.write!(Path.join(copied, "sentinel"), "replacement remains")

              :missing ->
                :ok
            end
          end
        )

      assert {:error, %{code: "unsafe_path"}} = result
      assert File.read!(Path.join(foreign, "sentinel")) == "foreign remains"

      assert File.read!(
               Path.join(displaced, hd(String.split(descriptor["id"], ".")) <> "/bundle.json")
             ) == raw

      case {replacement, copies(project)} do
        {:symlink, [name]} ->
          assert File.lstat!(name).type == :symlink
          File.rm!(name)

        {:directory, [name]} ->
          assert File.read!(Path.join(name, "sentinel")) == "replacement remains"
          File.rm_rf!(name)

        {:missing, []} ->
          :ok
      end

      File.rm_rf!(displaced)
      assert stages(project) == [] and copies(project) == []
      assert File.read!(Path.join(descriptor["dir"], "bundle.json")) == raw
    end
  end

  test "copy checks its allocation before use and the final bundle path before return", %{
    scope: scope,
    project: project
  } do
    descriptor = fixture(project)
    foreign = Path.join(project.dir, "before-cli-foreign")
    File.mkdir!(foreign)
    File.write!(Path.join(foreign, "sentinel"), "untouched")
    displaced = Path.join(project.dir, "before-cli-displaced")

    cancelled? = fn ->
      if not Process.get(:copy_replaced, false) do
        case copies(project) do
          [name] ->
            Process.put(:copy_replaced, true)
            File.rename!(name, displaced)
            File.ln_s!(foreign, name)

          [] ->
            :ok
        end
      end

      false
    end

    assert {:error, %{code: "unsafe_path"}} =
             CutPlan.copy(scope, project, descriptor, cancelled?: cancelled?)

    assert File.ls!(foreign) == ["sentinel"] and File.ls!(displaced) == []
    [link] = copies(project)
    File.rm!(link)
    File.rm_rf!(displaced)

    for mutation <- [:bundle_link, :missing_manifest] do
      moved = Path.join(project.dir, "bundle-#{mutation}")

      result =
        handoff(
          project,
          fn cancelled? -> CutPlan.copy(scope, project, descriptor, cancelled?: cancelled?) end,
          fn _ ->
            [copied] = copies(project)
            bundle = Path.join(copied, hd(String.split(descriptor["id"], ".")))

            case mutation do
              :bundle_link ->
                File.rename!(bundle, moved)
                File.ln_s!(foreign, bundle)

              :missing_manifest ->
                File.rm!(Path.join(bundle, "bundle.json"))
            end
          end
        )

      assert {:error, %{code: "unsafe_path"}} = result
      assert File.read!(Path.join(foreign, "sentinel")) == "untouched"
      assert copies(project) == [] and stages(project) == []
      File.rm_rf!(moved)
    end

    assert Clay.Process.os_pids() == []
  end

  defp handoff(project, operation, mutation) do
    parent = self()
    supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        cancelled? = fn ->
          if not Process.get(:handoff_paused, false) do
            case Path.wildcard(Project.path(project, "cut_candidates/.transport-*/manifest.json"),
                   match_dot: true
                 ) do
              [metadata] ->
                if completed_metadata?(metadata) do
                  Process.put(:handoff_paused, true)
                  send(parent, {:handoff, self(), metadata})

                  receive do
                    :resume -> :ok
                  after
                    @handoff_window + 15_000 -> raise "handoff barrier timed out"
                  end
                end

              [] ->
                :ok
            end
          end

          false
        end

        operation.(cancelled?)
      end)

    ref = task.ref

    {pid, metadata} =
      receive do
        {:handoff, pid, metadata} ->
          {pid, metadata}

        {^ref, result} ->
          flunk("operation returned before the handoff barrier: #{inspect(result)}")

        {:DOWN, ^ref, :process, _pid, reason} ->
          flunk("handoff worker exited: #{inspect(reason)}")
      after
        @handoff_window + 30_000 -> flunk("handoff barrier timed out")
      end

    mutation.(metadata)
    send(pid, :resume)
    Task.await(task, @handoff_window + 30_000)
  end

  defp wait_past(deadline, clock) do
    now =
      if clock == :system,
        do: System.system_time(:millisecond),
        else: System.monotonic_time(:millisecond)

    remaining = max(ceil(deadline) - now + 1, 0)
    ref = make_ref()
    Process.send_after(self(), {:deadline_passed, ref}, remaining)
    assert_receive {:deadline_passed, ^ref}, remaining + 1_000
  end

  defp completed_metadata?(filename) do
    case File.lstat(filename) do
      {:ok, %{type: :regular, size: size}} -> size > 0
      _ -> false
    end
  end

  defp fixture(project, changes \\ %{}, opts \\ []) do
    bytes = "synthetic transport bytes\0\xff"

    record =
      Map.merge(
        %{
          "project" => project.id,
          "requested_joint" => "press",
          "admission" => %{
            "ready" => false,
            "production_apply" => false,
            "complete" => false,
            "require_plan" => true
          }
        },
        changes
      )

    manifest = %{
      "version" => opts[:version] || 2,
      "created_at" => System.system_time(:second) - 60,
      "expires_at" => opts[:expires] || System.system_time(:second) + 3600,
      "record" => record,
      "capture" => %{
        "status" => "unavailable",
        "required" => ["scene"],
        "items" => %{},
        "reasons" => ["synthetic transport only"]
      },
      "dependencies" => [
        %{"name" => "transport-fixture", "group" => "test", "sha256" => sha("fixture")}
      ],
      "assets" => [
        %{
          "file" => "outputs/piece.stl",
          "role" => "model-piece",
          "sha256" => sha(bytes),
          "size" => byte_size(bytes)
        }
      ]
    }

    content =
      manifest |> Map.take(~w(version record capture dependencies assets)) |> canonical() |> sha()

    id = content <> "." <> sha(canonical(manifest))
    manifest = Map.put(manifest, "id", id)
    raw = canonical(manifest)
    dir = Project.path(project, "cut_candidates/bundles/#{content}")
    File.mkdir_p!(Path.join(dir, "outputs"))
    File.write!(Path.join(dir, "outputs/piece.stl"), bytes)
    File.write!(Path.join(dir, "bundle.json"), raw)
    %{"id" => id, "dir" => dir, "manifest_sha256" => sha(raw), "assets" => manifest["assets"]}
  end

  defp canonical(value) when is_map(value),
    do:
      "{" <>
        (value
         |> Enum.sort()
         |> Enum.map_join(",", fn {key, child} ->
           Jason.encode!(key) <> ":" <> canonical(child)
         end)) <> "}"

  defp canonical(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical/1) <> "]"

  defp canonical(value), do: Jason.encode!(value)
  defp sha(raw), do: :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)

  defp files(descriptor),
    do:
      Map.new(
        descriptor["assets"],
        &{&1["file"], File.read!(Path.join(descriptor["dir"], &1["file"]))}
      )

  defp stages(project),
    do: Path.wildcard(Project.path(project, "cut_candidates/.transport-*"), match_dot: true)

  defp copies(project),
    do: Path.wildcard(Project.path(project, "cut_candidates/.copy-*"), match_dot: true)

  defp restore(key, {:ok, value}), do: Application.put_env(:clay, key, value)
  defp restore(key, :error), do: Application.delete_env(:clay, key)

  defp evidence(label, submitted, descriptor, raw, request, original) do
    if root = System.get_env("CLAY_CUT_TRANSPORT_EVIDENCE") do
      dir = Path.join(root, label)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "submitted.json"), Jason.encode!(submitted))
      File.write!(Path.join(dir, "descriptor.json"), Jason.encode!(descriptor))
      File.write!(Path.join(dir, "bundle.json"), raw)
      File.write!(Path.join(dir, "request.json"), request)

      File.write!(
        Path.join(dir, "asset-hashes.json"),
        Jason.encode!(Map.new(original, fn {name, bytes} -> {name, sha(bytes)} end))
      )

      File.cp_r!(descriptor["dir"], Path.join(dir, "retained-source"))
    end
  end
end
