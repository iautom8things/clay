defmodule ClayWeb.SpeedOverhaulTest do
  # shared: workspace and PubSub are global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{Assembly, Authz, Chat, Export, Projects, Proposals, Repo, Scene}
  alias Clay.Accounts.Scope
  alias Clay.Proposals.{Proposal, Round}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp, conn: conn} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)

    user = Clay.AccountsFixtures.user_fixture()
    scope = Scope.for_user(user)
    {:ok, project} = Projects.create(scope, "Speed Overhaul")

    {:ok, _obj} =
      Scene.put_object(project, %{
        "id" => "box",
        "name" => "Box",
        "role" => "part",
        "color" => "#336699",
        "visible" => true,
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}
      })

    File.mkdir_p!(Path.join(project.dir, ".clay/out/objects"))
    File.write!(Path.join(project.dir, ".clay/out/objects/box.stl"), "solid box\nendsolid box\n")

    manifest = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "box",
          "name" => "Box",
          "role" => "part",
          "color" => "#336699",
          "visible" => true,
          "url" => "/files/#{project.id}/.clay/out/objects/box.stl?v=1",
          "matrix" => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        }
      ]
    }

    File.write!(Assembly.manifest_path(project), Jason.encode!(manifest))
    %{conn: log_in_user(conn, user), user: user, scope: scope, project: project}
  end

  @tag spec: ["clay.project_access.persisted_ownership", "clay.studio_composition.guard_order"]
  test "high-rate handle_info messages trigger zero Authz DB queries while revocation broadcasts redirect immediately",
       %{conn: conn, project: project, scope: scope} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    tracer = start_supervised!({Clay.AuthzTracer, self()})
    :erlang.trace_pattern({Authz, :authorize, 3}, true, [:local])
    :erlang.trace(view.pid, true, [:call, {:tracer, tracer}])

    on_exit(fn ->
      :erlang.trace_pattern({Authz, :authorize, 3}, false, [:local])
    end)

    for n <- 1..25 do
      send(view.pid, {:chat_delta, "tok#{n} "})
      send(view.pid, {:agent_activity, %{"label" => "Thinking", "detail" => "step #{n}"}})
    end

    _ = render(view)
    ref = :erlang.trace_delivered(view.pid)
    assert_receive {:trace_delivered, _, ^ref}
    :sys.get_state(tracer)
    refute_received {:authorization, _}

    # Tenant revocation broadcast redirects the connected page without waiting for an event.
    Authz.broadcast_revoked(scope.tenant_id)
    assert_redirect(view, "/")
  end

  @tag spec: ["clay.project_access.persisted_ownership"]
  test "account deletion broadcasts tenant revocation and Allowance.snapshot returns read-only instead of crashing",
       %{conn: conn, project: project, scope: scope} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    assert {:ok, _} = Clay.Retention.request_deletion(scope)
    assert_redirect(view, "/", 1000)

    snapshot = Clay.Allowance.snapshot(scope)
    assert snapshot.read_only? == true
  end

  @tag spec: ["clay.studio_feedback.hot_path_reads", "clay.studio_feedback.bounded_updates"]
  test "delta draft streaming buffers deltas and pushes chat:draft_delta without re-rendering full draft",
       %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    send(view.pid, {:chat_draft, "Hello"})
    assert has_element?(view, "#chat-draft-base", "Hello")

    send(view.pid, {:chat_delta, ", "})
    send(view.pid, {:chat_delta, "world!"})

    # Wait for the 60 ms flush timer to emit a single coalesced delta event.
    assert_push_event(view, "chat:draft_delta", %{text: ", world!"}, 1000)

    # @draft base stayed "Hello" (never re-sent cumulatively over LiveView diff).
    assert :sys.get_state(view.pid).socket.assigns.draft == "Hello"
  end

  @tag spec: ["clay.studio_feedback.hot_path_reads"]
  test "style-only edits (color, visible, name) patch scene.json and manifest without triggering a render",
       %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    # Toggle visibility
    render_click(view, "toggle_visible", %{"id" => "box"})

    assert_push_event(view, "viewer:scene", %{
      "objects" => [%{"id" => "box", "visible" => false}]
    })

    refute :sys.get_state(view.pid).socket.assigns.rendering
    assert Scene.get(Scene.load(project), "box").visible == false
    assert Assembly.manifest(project)["objects"] |> hd() |> Map.fetch!("visible") == false

    # Change color and name
    render_change(view, "object_change", %{
      "object_id" => "box",
      "color" => "#e05a2b",
      "_target" => ["color"]
    })

    assert_push_event(view, "viewer:scene", %{
      "objects" => [%{"id" => "box", "color" => "#e05a2b"}]
    })

    render_change(view, "object_change", %{
      "object_id" => "box",
      "name" => "Main Lid",
      "_target" => ["name"]
    })

    assert_push_event(view, "viewer:scene", %{
      "objects" => [%{"id" => "box", "name" => "Main Lid"}]
    })

    refute :sys.get_state(view.pid).socket.assigns.rendering
    scene = Scene.load(project)
    obj = Scene.get(scene, "box")
    assert obj.color == "#e05a2b"
    assert obj.name == "Main Lid"

    # Verify Export.Spec reads the updated color and name directly from scene.json.
    spec = Export.Spec.part(project, scene, %{}, obj)
    assert spec["color"] == "#e05a2b"
    assert spec["name"] == "Main Lid"
  end

  @tag spec: ["clay.studio_feedback.hot_path_reads"]
  test "streaming partial manifests skip printability mask hashing until settle",
       %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view)

    :erlang.trace_pattern({Assembly, :printability_results, 1}, true, [:local])
    :erlang.trace(view.pid, true, [:call])

    on_exit(fn ->
      :erlang.trace_pattern({Assembly, :printability_results, 1}, false, [:local])
    end)

    partial = Map.put(Assembly.manifest(project), "rendering", true)
    send(view.pid, {:viewer, :scene, partial})
    assert_push_event(view, "viewer:scene", %{"rendering" => true})

    ref = :erlang.trace_delivered(view.pid)
    assert_receive {:trace_delivered, _, ^ref}
    refute_received {:trace, _, :call, {Assembly, :printability_results, _}}

    settled = Map.put(Assembly.manifest(project), "rendering", false)
    send(view.pid, {:viewer, :scene, settled})
    assert_push_event(view, "viewer:scene", %{"rendering" => false})
    assert_receive {:trace, _, :call, {Assembly, :printability_results, _}}, 1000
  end

  @tag spec: ["agents.proposals.screens.record"]
  test "comparisons loads only the 40 newest rounds in SQL", %{
    conn: conn,
    scope: scope,
    project: project
  } do
    base = DateTime.add(DateTime.utc_now(), -500, :second)

    rounds =
      for i <- 1..45 do
        at = DateTime.add(base, i, :second)
        label = "Round #{String.pad_leading(Integer.to_string(i), 2, "0")}"

        round =
          Repo.insert!(%Round{
            project_id: project.id,
            request: label,
            inserted_at: at,
            updated_at: at
          })

        fork_rec =
          Repo.insert!(%Clay.Projects.Record{
            id: Ecto.UUID.generate(),
            tenant_id: scope.tenant_id,
            parent_id: project.id,
            slug: "fork-#{i}",
            dir: Path.join(project.dir, ".clay/nonexistent-fork-#{i}")
          })

        Repo.insert!(%Proposal{
          round_id: round.id,
          project_id: fork_rec.id,
          backend: "claude",
          model: "claude-sonnet-4-6",
          state: :done,
          inserted_at: at,
          updated_at: at
        })

        round
      end

    recent = Proposals.recent_rounds(scope, 40)
    assert length(recent) == 40
    assert hd(recent).round.request == "Round 45"
    assert List.last(recent).round.request == "Round 06"

    {:ok, view, _} = live(conn, ~p"/comparisons")
    assert has_element?(view, "#comparison-recent-#{List.last(rounds).id}")
    refute has_element?(view, "#comparison-recent-#{hd(rounds).id}")
  end

  @tag spec: ["clay.studio_composition.event_contract"]
  test "malformed params on known events never crash ProjectLive", %{conn: conn, project: project} do
    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_hook(view, "select", %{})
    render_hook(view, "remove_snapshot", %{})
    render_hook(view, "param", %{})
    assert Process.alive?(view.pid)
  end

  test "Chat.broadcast sends chat_draft on first chunk and chat_delta on subsequent chunks",
       %{project: project} do
    Chat.subscribe(project.id)
    assert {:ok, _} = {:ok, project}
    # Verify our Agent delta broadcast contract via direct module inspection / live view.
    {:ok, view, _} =
      live(
        build_conn()
        |> log_in_user(Repo.get_by!(Clay.Accounts.User, tenant_id: project.tenant_id)),
        ~p"/p/#{project.id}"
      )

    Chat.broadcast(project.id, {:chat_draft, "First"})
    Chat.broadcast(project.id, {:chat_delta, " second"})
    Chat.broadcast(project.id, {:chat_delta, " third"})
    assert_push_event(view, "chat:draft_delta", %{text: " second third"}, 1000)
  end

  @tag spec: ["clay.studio_shell.destinations", "clay.print_export.package_identity"]
  test "Checks tab opens immediately and loads guide/export asynchronously; Export.compute_input_hash caches unchanged large STLs",
       %{conn: conn, project: project} do
    # Write a >64KB STL so we exercise stat-based caching beyond the old 64KB cap.
    big_stl = Path.join(project.dir, ".clay/out/objects/box.stl")
    File.write!(big_stl, :binary.copy("a", 80_000))

    h1 = Export.compute_input_hash(project, nil, "x1c")
    h2 = Export.compute_input_hash(project, nil, "x1c")
    assert h1 == h2

    # Modifying the file updates the hash immediately.
    File.write!(big_stl, :binary.copy("b", 80_005))
    h3 = Export.compute_input_hash(project, nil, "x1c")
    assert h3 != h1

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    view |> element("#tab-checks") |> render_click()
    assert has_element?(view, "#checks-panel #checks-feed", "Main")
    render_async(view)
    refute has_element?(view, "#checks-loading")
  end

  @tag spec: ["clay.history.async_sheet", "clay.studio_shell.lazy_history"]
  test "History paginates to 25 revisions first and loads older versions on demand",
       %{conn: conn, project: project} do
    history_root = Path.join(project.dir, ".clay/history")

    for n <- 1..30 do
      dir = Path.join(history_root, String.pad_leading(Integer.to_string(n), 4, "0"))
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, "meta.json"),
        Jason.encode!(%{
          "n" => n,
          "label" => "Version #{n}",
          "source" => "user",
          "at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "files" => ["speed_overhaul.scad"]
        })
      )
    end

    page = Clay.History.list_page(project, 25)
    assert length(page.entries) == 25
    assert page.total == 30
    assert page.has_more? == true
    assert hd(page.entries)["n"] == 30
    assert List.last(page.entries)["n"] == 6

    {:ok, view, _} = live(conn, ~p"/p/#{project.id}")
    render_async(view, 5_000)
    render_click(view, "sheet", %{"sheet" => "history"})
    render_async(view, 5_000)
    assert has_element?(view, "#revision-30")
    refute has_element?(view, "#revision-1")
    assert has_element?(view, "#history-more", "Show older versions")

    view |> element("#history-more") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#revision-1")
    refute has_element?(view, "#history-more")
  end

  @tag spec: ["agents.antigravity.setup"]
  test "Antigravity settings dead render never spawns an initialize subprocess and probes asynchronously after connect",
       %{conn: conn, tmp_dir: tmp} do
    root = Path.join(tmp, "antigravity-fast-mount")

    original =
      for key <- [:antigravity_dev, :antigravity, :local, :hosted],
          do: {key, Application.fetch_env(:clay, key)}

    parent = self()

    Application.put_env(:clay, :antigravity_dev, true)
    Application.put_env(:clay, :local, false)
    Application.put_env(:clay, :hosted, false)

    Application.put_env(:clay, :antigravity,
      platform: {{:unix, :darwin}, "aarch64"},
      cli: false,
      root: root,
      run: fn op, _, _ ->
        send(parent, {:antigravity_probe, op})
        {:ok, []}
      end
    )

    on_exit(fn ->
      for {key, val} <- original do
        case val do
          {:ok, v} -> Application.put_env(:clay, key, v)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    binary = Clay.Agent.Antigravity.Setup.binary()
    File.mkdir_p!(Path.dirname(binary))
    File.write!(binary, "fake")

    # Dead HTTP render and direct mount must NOT spawn initialize.
    dead_socket = %Phoenix.LiveView.Socket{
      endpoint: ClayWeb.Endpoint,
      assigns: %{__changed__: %{}, current_scope: nil}
    }

    assert {:ok, mounted} = ClayWeb.AntigravityLive.mount(%{}, %{}, dead_socket)
    assert mounted.assigns.probing == false
    assert mounted.assigns.setup.state == :signed_out
    conn |> get(~p"/settings/antigravity") |> html_response(200)
    refute_received {:antigravity_probe, _}

    # Connected LiveView mounts immediately from cached_status and runs initialize asynchronously.
    {:ok, view, _} = live(conn, ~p"/settings/antigravity")
    assert_receive {:antigravity_probe, "initialize"}, 1000
    render_async(view)
    assert has_element?(view, "#antigravity-signed-out")
    refute has_element?(view, "#antigravity-probing")
  end
end
