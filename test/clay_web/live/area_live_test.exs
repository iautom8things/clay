defmodule ClayWeb.AreaLiveTest do
  # shared: application config area_follow_dwell_ms, hosted, screen_chat, template_router and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  import Clay.FakeAgentCLI

  alias Clay.{Assembly, Chat, History, Project, Projects, Scene}
  alias Clay.MCP.{LocalActor, Parity, Tools}
  alias Clay.Workpad.Drafts

  setup :register_and_log_in_local_owner

  setup do
    workspace = Application.fetch_env!(:clay, :workspace)
    dwell = Application.get_env(:clay, :area_follow_dwell_ms)

    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-area-live-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    Application.put_env(:clay, :workspace, dir)
    Application.put_env(:clay, :area_follow_dwell_ms, 60_000)
    root = Path.join(dir, "zt_areas")
    File.mkdir_p!(Path.join(root, ".clay/out"))
    File.write!(Path.join(root, "main.scad"), "wall = 2; // [1:1:8]\ncube(wall);\n")

    File.write!(
      Path.join(root, ".clay/out/scene.json"),
      Jason.encode!(%{version: "main-1", objects: []})
    )

    project = Projects.get!("zt_areas")

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, workspace)

      if dwell,
        do: Application.put_env(:clay, :area_follow_dwell_ms, dwell),
        else: Application.delete_env(:clay, :area_follow_dwell_ms)

      File.rm_rf(dir)
    end)

    %{project: project, actor: %LocalActor{tenant_id: project.tenant_id, project_id: project.id}}
  end

  defp open(ctx, name, rendered? \\ true) do
    result = Tools.call("open_draft", %{"name" => name}, ctx.project.id, ctx.actor)
    refute result.isError, inspect(result)
    meta = Enum.find(Drafts.list(ctx.project), &(&1["name"] == name))
    draft = Drafts.project(ctx.project, meta)
    if rendered?, do: manifest(draft, "#{meta["id"]}-1")
    {meta["id"], draft}
  end

  defp manifest(project, version, objects \\ []) do
    File.mkdir_p!(Project.path(project, "out"))
    data = %{"version" => version, "objects" => objects, "negatives" => [], "collisions" => []}
    File.write!(Assembly.manifest_path(project), Jason.encode!(data))
    data
  end

  defp pick(view, id), do: view |> element("#area-#{id}") |> render_click()

  # Flush the existing chat batch before clicking a newly posted note.
  # StudioTurnTest covers the real batching cadence.
  defp flush_turn(view) do
    case :sys.get_state(view.pid).socket.assigns.turn_stream_timer do
      {_, token} ->
        send(view.pid, {:turn_stream_flush, token})
        render(view)

      nil ->
        :ok
    end
  end

  defp update(view, id) do
    send(view.pid, {:area, :working, id})
    send(view.pid, {:area, :updated, id})
    render(view)
  end

  defp running(view) do
    send(view.pid, {:agent, :running})
    render(view)
  end

  defp hashes(project) do
    for file <- Path.wildcard(Path.join(project.dir, "**/*"), match_dot: true),
        File.regular?(file),
        into: %{},
        do: {file, :crypto.hash(:sha256, File.read!(file))}
  end

  @tag spec: "clay.drafting_views.switcher"
  test "the switcher appears when a real tool opens a draft", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#area-switcher #area-main")
    {id, draft} = open(ctx, "Sliding lid", false)
    assert has_element?(view, "#area-switcher[phx-hook=AreaSwitcher]")
    assert has_element?(view, "#area-main[aria-pressed=true]", "Main")
    assert has_element?(view, "#area-#{id}", "Sliding lid")
    {other, _} = open(ctx, "Other", false)
    manifest(draft, "changed")
    File.touch!(Assembly.manifest_path(draft), 2_000_000_000)
    Chat.broadcast(ctx.project.id, {:areas, :changed})

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#area-switcher button")
      |> LazyHTML.attribute("id")

    assert ids == ["area-main", "area-#{id}", "area-#{other}"]
    send(view.pid, {:area, :working, id})
    assert has_element?(view, "#area-#{id} [style*='--k-agent']")
    send(view.pid, {:area, :updated, id})
    refute has_element?(view, "#area-#{id} [style*='--k-agent']")
    send(view.pid, {:agent, :idle})
    render(view)
    refute has_element?(view, "#area-#{id} [style*='--k-agent']")
  end

  @tag spec: "clay.drafting_views.flip_shows_the_draft"
  test "picking a draft sends its scene, clears highlight, fits and keeps Chat", ctx do
    {id, _} = open(ctx, "Sliding lid")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    assert_push_event(view, "viewer:scene", %{"version" => "sliding-lid-1"})
    assert_push_event(view, "viewer:select", %{id: nil})
    assert_push_event(view, "viewer:camera", %{view: "fit"})
    assert has_element?(view, "#viewer[data-area='#{id}']")
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    pick(view, "main")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#tab-chat[aria-selected=true]")

    # Fake values no area chip can send, including invalid types and foreign ids.
    for bad <- ["..", "a/b", "another-project", nil, %{}] do
      render_hook(view, "area_pick", %{"area" => bad})
      refute has_element?(view, "#viewer[data-area]")
    end
  end

  @tag spec: "clay.drafting_views.manifest_urls_resolve"
  test "every draft URL resolves for its owner, also after the project moves", ctx do
    {id, draft} = open(ctx, "Lid with spaces")

    urls =
      for filename <- ["lid one.stl", "marks.json", "paint.json", "negative.stl", "collision.stl"] do
        file = Project.path(draft, "out/" <> filename)
        File.write!(file, "data")
        Project.url(draft, file)
      end

    [part, marks, paint, negative, collision] = urls

    data = %{
      "version" => "urls",
      "objects" => [
        %{
          "id" => "lid",
          "url" => part,
          "marks" => %{"url" => marks},
          "paint" => %{"url" => paint}
        }
      ],
      "negatives" => [%{"url" => negative}],
      "collisions" => [%{"url" => collision}]
    }

    File.write!(Assembly.manifest_path(draft), Jason.encode!(data))
    project = Projects.update(ctx.project, title: "Moved draft test")
    stranger = Clay.AccountsFixtures.user_fixture()
    stranger_conn = log_in_user(build_conn(), stranger)

    for move? <- [false, true] do
      project = if move?, do: elem(Projects.move_to_title(project), 1), else: project
      mapped = Drafts.viewer_manifest(project, id)
      [object] = mapped["objects"]

      urls = [
        object["url"],
        object["marks"]["url"],
        object["paint"]["url"],
        hd(mapped["negatives"])["url"],
        hd(mapped["collisions"])["url"]
      ]

      for url <- urls do
        assert get(ctx.conn, url).status == 200
        assert get(stranger_conn, url).status == 404
      end

      assert File.read!(
               Assembly.manifest_path(Drafts.project(project, elem(Drafts.get(project, id), 1)))
             ) == Jason.encode!(data)
    end
  end

  @tag spec: "clay.drafting_views.read_only_on_the_server"
  test "all events off the allowlist and future events are refused before any write", ctx do
    {id, _} = open(ctx, "Safe")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    before = hashes(ctx.project)
    fingerprint = History.fingerprint(ctx.project)

    events =
      Map.keys(Parity.table()) -- (ClayWeb.ProjectLive.area_allowed() ++ ["viewer:selected"])

    for event <- ["future_mutation" | events] do
      render_hook(view, event, %{
        "tab" => "objects",
        "id" => "main",
        "_target" => ["wall"],
        "wall" => "7"
      })

      assert has_element?(view, "[role=status]", "Edit in Main"),
             event
    end

    assert History.fingerprint(ctx.project) == fingerprint
    assert hashes(ctx.project) == before
    render_hook(view, "viewer:moved", %{"id" => "main", "position" => [9, 9, 9]})
    assert_push_event(view, "viewer:scene", %{"version" => "safe-1"})
    render_hook(view, "viewer:selected", %{"id" => "other"})
    assert has_element?(view, "#viewer[data-area='safe']")
  end

  @tag spec: "clay.drafting_views.controls_hidden"
  test "draft controls and words describe only the draft", ctx do
    {id, _} = open(ctx, "Sliding lid", false)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)

    for selector <-
          ~w(#tab-media #laser-button #menu-history #menu-plugins #menu-guide #menu-render #toast-undo),
        do: refute(has_element?(view, selector))

    assert has_element?(view, ".shell-status", "Draft: Sliding lid")
    view |> element("#command-parts") |> render_click()
    assert has_element?(view, "#area-empty", "Nothing here yet")
    assert has_element?(view, "#area-pad", "Pictures and notes")
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "updates refresh only the selected draft and Main keeps its newest scene", ctx do
    {a, draft} = open(ctx, "A")
    {b, _} = open(ctx, "B")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, a)
    assert_push_event(view, "viewer:scene", %{"version" => "a-1"})
    manifest(draft, "a-2")
    update(view, a)
    assert_push_event(view, "viewer:scene", %{"version" => "a-2"})
    update(view, b)
    assert has_element?(view, "#viewer[data-area=a]")
    refute_push_event(view, "viewer:scene", _)
    main = manifest(ctx.project, "main-2")
    send(view.pid, {:viewer, :scene, main})
    render(view)
    assert has_element?(view, "#viewer[data-area=a][data-scene-url*='main-2']")
    refute_push_event(view, "viewer:scene", _)
    pick(view, "main")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#viewer[data-scene-url*='main-2']")
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "render notifications refresh the visible draft once without following another draft",
       ctx do
    {a, draft_a} = open(ctx, "A")
    {_, draft_b} = open(ctx, "B")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    pick(view, a)
    assert_push_event(view, "viewer:scene", %{"version" => "a-1"})

    Chat.broadcast(ctx.project.id, {:area, :rendering, a})
    assert has_element?(view, "#viewer[data-rendering=true]")
    assert {:ok, rendered} = Assembly.render(draft_a, views: false)
    version = rendered.manifest["version"]
    assert has_element?(view, "#viewer[data-area=a][data-rendering=false]")
    assert_push_event(view, "viewer:scene", %{"version" => ^version})
    Chat.broadcast(ctx.project.id, {:area, :rendered, a})
    render(view)
    refute_push_event(view, "viewer:scene", _)

    assert {:ok, _} = Assembly.render(draft_b, views: false)
    assert has_element?(view, "#viewer[data-area=a][data-rendering=false]")
    refute_push_event(view, "viewer:scene", _)
  end

  @tag spec: "clay.drafting_views.follows_the_agent"
  test "a render waits for tool completion before auto-follow", ctx do
    {id, draft} = open(ctx, "Growing", false)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    manifest(draft, "ready")
    Chat.broadcast(ctx.project.id, {:area, :rendered, id})
    refute has_element?(view, "#viewer[data-area]")
    refute_push_event(view, "viewer:scene", _)
    update(view, id)
    assert has_element?(view, "#viewer[data-area='#{id}']")
  end

  @tag :openscad
  @tag spec: "clay.drafting_views.live_updates"
  test "look broadcasts a draft render before the tool completes", ctx do
    {id, draft} = open(ctx, "Wall 2.6 mm")
    File.write!(Path.join(draft.dir, "wall.scad"), "cube([20, 2.6, 10]);\n")

    {:ok, _} =
      Scene.put_object(draft, %{
        "id" => "wall",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "wall.scad"}
      })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    assert_push_event(view, "viewer:scene", %{"version" => "wall-2-6-mm-1"})
    Chat.subscribe(ctx.project.id)
    result = Tools.call("look", %{"draft" => id}, ctx.project.id, ctx.actor)
    refute result.isError, inspect(result)

    stages =
      for _ <- 1..3 do
        assert_receive {:area, stage, ^id} when stage in [:rendering, :rendered, :updated]
        stage
      end

    assert stages == [:rendering, :rendered, :updated]
    version = Assembly.manifest(draft)["version"]
    assert_push_event(view, "viewer:scene", %{"version" => ^version})
    refute has_element?(view, "#area-#{id} [style*='--k-agent']")
  end

  @tag spec: "clay.drafting_views.switcher"
  test "a completed call clears only its own working dot", ctx do
    {a, _} = open(ctx, "A")
    {b, _} = open(ctx, "B")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    send(view.pid, {:area, :working, a})
    assert has_element?(view, "#area-#{a} [style*='--k-agent']")
    send(view.pid, {:area, :updated, a})
    refute has_element?(view, "#area-#{a} [style*='--k-agent']")
    send(view.pid, {:area, :working, b})
    send(view.pid, {:area, :updated, a})
    assert has_element?(view, "#area-#{b} [style*='--k-agent']")
    send(view.pid, {:area, :updated, b, :pull})
    refute has_element?(view, "#area-#{b} [style*='--k-agent']")
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "a draft's partial manifest sweeps only while a render holds the draft", ctx do
    {id, draft} = open(ctx, "A")

    File.write!(
      Assembly.manifest_path(draft),
      Jason.encode!(%{
        "version" => "dead",
        "rendering" => true,
        "objects" => [],
        "negatives" => [],
        "collisions" => []
      })
    )

    owner = self()

    holder =
      start_supervised!(
        {Task,
         fn ->
           Assembly.while_idle(draft, fn ->
             send(owner, :held)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :held
    {:ok, held_view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(held_view, id)
    assert has_element?(held_view, "#viewer[data-area=#{id}][data-rendering=true]")
    ref = Process.monitor(holder)
    send(holder, :release)
    assert_receive {:DOWN, ^ref, :process, ^holder, _}

    # Nothing holds the draft now, so the render that wrote the partial is dead.
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    render_async(view, 60_000)
    assert has_element?(view, "#viewer[data-area=#{id}][data-rendering=false]")
  end

  @tag spec: "clay.drafting_views.live_updates"
  test "a render error stops only the visible draft's sweep", ctx do
    {id, _} = open(ctx, "A")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    send(view.pid, {:area, :rendering, id})
    assert has_element?(view, "#viewer[data-rendering=true]")
    send(view.pid, {:area, :render_error, "other", "Offscreen failure"})
    assert has_element?(view, "#viewer[data-rendering=true]")
    refute has_element?(view, "#flash-error", "Offscreen failure")
    send(view.pid, {:area, :render_error, id, "Wall did not render"})
    assert has_element?(view, "#viewer[data-rendering=false]")
    assert has_element?(view, "#flash-error", "Wall did not render")
  end

  @tag spec: "clay.drafting_areas.safe_names"
  test "the draft chip and header keep a decimal in its name", ctx do
    {id, _} = open(ctx, "Wall 2.6 mm")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#area-#{id}", "Wall 2.6 mm")
    pick(view, id)
    assert has_element?(view, ".shell-status", "Draft: Wall 2.6 mm")
  end

  @tag spec: "clay.drafting_views.follows_the_agent"
  test "an unrendered draft follows immediately during a running turn with violet frame and live dot",
       ctx do
    {id, draft} = open(ctx, "Growing", false)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    update(view, id)
    assert has_element?(view, "#viewer[data-area=growing]")
    assert has_element?(view, "#stage-draft-frame[data-active=true][data-live=true]")
    assert has_element?(view, ".shell-status .shell-agent-dot")
    assert has_element?(view, ".shell-status .shell-live-dot")
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    manifest(draft, "ready")
    update(view, id)
    assert has_element?(view, "#viewer[data-area=growing]")
  end

  @tag spec: "clay.studio_director.framing"
  test "replaced Main parts are pushed as main_ghosts when viewing a draft", ctx do
    main_part = %{
      "id" => "lid",
      "name" => "Lid",
      "role" => "part",
      "url" => "/files/#{ctx.project.id}/.clay/out/lid-v1.stl",
      "h" => "hash-v1"
    }

    draft_part = %{
      "id" => "lid",
      "name" => "Lid",
      "role" => "part",
      "url" => "/files/#{ctx.project.id}/.clay/drafts/tweak/.clay/out/lid-v2.stl",
      "h" => "hash-v2"
    }

    manifest(ctx.project, "main-with-lid", [main_part])
    {id, draft} = open(ctx, "Tweak", false)
    manifest(draft, "tweak-v2", [draft_part])
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)

    assert_push_event(view, "viewer:scene", %{
      "version" => "tweak-v2",
      "main_ghosts" => [%{"id" => "lid", "h" => "hash-v1"}]
    })
  end

  @tag spec: "clay.drafting_views.dwell"
  test "quick calls wait once and follow the newest draft when due", ctx do
    {a, _} = open(ctx, "A")
    {b, _} = open(ctx, "B")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    update(view, a)
    update(view, b)
    update(view, a)
    update(view, b)
    assert has_element?(view, "#viewer[data-area=a]")
    send(view.pid, :area_follow_due)
    render(view)
    assert has_element?(view, "#viewer[data-area=b]")
  end

  @tag :openscad
  @tag spec: "clay.drafting_views.returns_after_a_copy"
  test "copy returns from any draft and starts a dwell on Main", ctx do
    {a, draft_a} = open(ctx, "A")
    File.write!(Path.join(draft_a.dir, "a.scad"), "wall = 4; // [1:1:8]\ncube(wall);\n")

    {:ok, _} =
      Scene.put_object(draft_a, %{
        "id" => "a",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "a.scad"}
      })

    {b, draft} = open(ctx, "B")
    File.write!(Path.join(draft.dir, "piece.scad"), "cube(3);\n")

    {:ok, _} =
      Scene.put_object(draft, %{
        "id" => "piece",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "piece.scad"}
      })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=tune")
    running(view)
    update(view, a)
    view |> element("#command-talk") |> render_click()

    result =
      Tools.call(
        "copy_objects",
        %{"from" => b, "to" => "main", "objects" => ["piece"]},
        ctx.project.id,
        ctx.actor
      )

    refute result.isError, inspect(result)
    render(view)
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    send(view.pid, :area_follow_due)
    render(view)
    refute has_element?(view, "#viewer[data-area]")
    update(view, b)
    refute has_element?(view, "#viewer[data-area]")
    send(view.pid, :area_follow_due)
    render(view)
    assert has_element?(view, "#viewer[data-area=b]")
  end

  @tag spec: "clay.drafting_views.flip_by_hand_stays"
  test "a chip tap holds through updates, copy and show_user for the turn", ctx do
    {a, _} = open(ctx, "A")
    {b, _} = open(ctx, "B")

    for target <- ["main", a, b] do
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
      running(view)
      update(view, a)
      pick(view, target)
      update(view, b)
      send(view.pid, {:area, :copied, a})
      ref = make_ref()
      other = if target == b, do: a, else: b
      send(view.pid, {:show_user, %{"area" => other, "camera" => %{"azimuth" => 0}}, self(), ref})
      render(view)
      assert_receive {:stayed, ^ref}

      result =
        Tools.call("show_user", %{"draft" => other, "view" => "front"}, ctx.project.id, ctx.actor)

      refute result.isError
      assert Enum.any?(result.content, &String.contains?(&1[:text] || "", "view stayed"))

      if target == "main",
        do: refute(has_element?(view, "#viewer[data-area]")),
        else: assert(has_element?(view, "#viewer[data-area='#{target}']"))

      refute has_element?(view, "#area-#{other} [style*='--k-agent']")
      send(view.pid, {:agent, :idle})
      render(view)
      pick(view, "main")
      running(view)
      update(view, b)
      assert has_element?(view, "#viewer[data-area=b]")
      GenServer.stop(view.pid)
    end
  end

  @tag spec: "clay.drafting_views.flip_by_hand_stays"
  test "rejoining keeps a hand-picked draft through sheet events and later tool results", ctx do
    {a, _} = open(ctx, "Hook")
    {b, _} = open(ctx, "Magnet")
    original = Application.fetch_env(:clay, :claude)
    on_exit(fn -> restore_env(%{claude: original}) end)
    Chat.subscribe(ctx.project.id)
    start_supervised!({Clay.Agent, ctx.project.id})
    start_comment_turn(ctx.project, ctx.project.dir, "claude", "Compare two options")

    item =
      Chat.append(ctx.project, :pad_item,
        source: "look",
        pictures: [],
        area_id: b,
        area_name: "Magnet"
      )

    turn = Clay.Workpad.studio_context(ctx.project).turn_id
    assert is_binary(turn)

    for {held, wanted, saved_turn} <- [{a, a, turn}, {"main", nil, turn}, {a, b, "previous-turn"}] do
      hold =
        Jason.encode!(%{
          project: ctx.project.id,
          turn: saved_turn,
          area: if(held == "main", do: held, else: "draft:" <> held)
        })

      conn = put_connect_params(ctx.conn, %{"area_hold" => hold})
      {:ok, view, _} = live(conn, ~p"/p/#{ctx.project.id}")
      flush_turn(view)
      view |> element("#pad-tile-#{item["id"]}") |> render_click()
      view |> element("#chapter-detail-close") |> render_click()
      update(view, b)
      send(view.pid, :area_follow_due)

      if wanted,
        do: assert(has_element?(view, "#viewer[data-area='#{wanted}']")),
        else: refute(has_element?(view, "#viewer[data-area]"))

      GenServer.stop(view.pid)
    end

    assert :ok = Clay.Agent.stop_turn(ctx.project.id)
  end

  @tag spec: "clay.drafting_views.holds"
  test "Main work holds until the next update after it closes", ctx do
    {id, _} = open(ctx, "A")

    for hold <- ["objects", "media", "history"] do
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
      running(view)

      if hold == "history",
        do: view |> element("#menu-history") |> render_click(),
        else:
          view
          |> element("#command-#{if hold == "objects", do: "parts", else: hold}")
          |> render_click()

      update(view, id)
      refute has_element?(view, "#viewer[data-area]")

      if hold == "history",
        do: view |> element("#history-close") |> render_click(),
        else: view |> element("#command-talk") |> render_click()

      update(view, id)
      assert has_element?(view, "#viewer[data-area=a]")
      GenServer.stop(view.pid)
    end
  end

  @tag spec: "clay.drafting_views.turn_end_clears"
  test "turn end leaves a draft in view and a reload starts on Main", ctx do
    {id, _} = open(ctx, "A")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    update(view, id)
    send(view.pid, {:agent, :idle})
    render(view)
    assert has_element?(view, "#viewer[data-area=a]")
    {:ok, fresh, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    refute has_element?(fresh, "#viewer[data-area]")
  end

  @tag spec: "clay.drafting_views.discard_falls_back"
  test "discard removes its chip and falls back with plain words", ctx do
    {id, _} = open(ctx, "A")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    refute Tools.call("discard_draft", %{"draft" => id}, ctx.project.id, ctx.actor).isError
    assert has_element?(view, "[role=status]", "That draft is gone")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#area-switcher #area-main[aria-pressed=true]")
  end

  @tag spec: "clay.drafting_views.read_only_tune"
  test "Tune uses the draft's values and never changes Main's pick", ctx do
    {id, draft} = open(ctx, "Parametric")
    File.write!(Path.join(draft.dir, "lid.scad"), "wall = 3; // [1:1:8]\ncube(wall);\n")

    {:ok, _} =
      Scene.put_object(draft, %{
        "id" => "lid",
        "name" => "Lid",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "lid.scad"}
      })

    {:ok, _} =
      Scene.put_object(draft, %{
        "id" => "held",
        "name" => "Held tool",
        "role" => "fixture",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [5, 6, 7]}
      })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    view |> element("#command-tune") |> render_click()
    assert has_element?(view, "#tune-tab fieldset[disabled]")
    refute has_element?(view, "#tune-tab form[phx-change]")
    assert has_element?(view, "#tune-read-only", "This view is read-only")
    assert has_element?(view, "#tune-tab input[name=wall][value='3']")
    # The draft form is disabled and has no change event. Fake an edit to prove refusal.
    render_hook(view, "param", %{"_target" => ["wall"], "wall" => "7"})
    view |> element("#tune-pick-held") |> render_click()
    assert has_element?(view, "#tune-tab #size-form-held")
    refute has_element?(view, "#tune-tab form[phx-change], #tune-tab form[phx-submit]")
    view |> element("#tune-pick-lid") |> render_click()
    assert has_element?(view, "#tune-tab input[name=wall][value='3']")
    pick(view, "main")
    view |> element("#command-tune") |> render_click()
    assert has_element?(view, "#tune-tab input[name=wall][value='2']")
    view |> form("#tune-tab form", wall: "4") |> render_change(%{"_target" => ["wall"]})
    assert has_element?(view, "#tune-tab input[name=wall][value='4']")
    render_async(view)
  end

  @tag spec: "clay.drafting_views.show_user"
  test "show_user flips to a draft, then Main, and refuses Main panels on drafts", ctx do
    {id, _} = open(ctx, "A")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    result =
      Tools.call("show_user", %{"draft" => id, "view" => "front"}, ctx.project.id, ctx.actor)

    refute result.isError
    assert has_element?(view, "#viewer[data-area=a]")
    assert_push_event(view, "viewer:show", %{"camera" => %{"azimuth" => _}})
    refute Tools.call("show_user", %{"view" => "front"}, ctx.project.id, ctx.actor).isError
    refute has_element?(view, "#viewer[data-area]")

    for key <- ~w(step tab texture color curve_split) do
      result = Tools.call("show_user", %{"draft" => id, key => 1}, ctx.project.id, ctx.actor)
      assert result.isError
    end

    assert Tools.call(
             "show_user",
             %{"draft" => "missing", "view" => "front"},
             ctx.project.id,
             ctx.actor
           ).isError
  end

  @tag spec: "clay.drafting_views.nothing_leaks"
  test "a shared object id cannot change Main's selection or Tune values", ctx do
    for draft_id <- ["main", "other"] do
      {id, draft} = open(ctx, "Draft #{draft_id}")
      File.write!(Path.join(draft.dir, "part.scad"), "wall = 6; // [1:1:8]\ncube(wall);\n")

      {:ok, _} =
        Scene.put_object(draft, %{
          "id" => draft_id,
          "name" => "Draft part",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "part.scad"}
        })

      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=tune&sel=main")
      assert has_element?(view, "#tune-tab input[name=wall][value='2']")
      pick(view, id)
      assert has_element?(view, "#tune-tab input[name=wall][value='6']")
      render_hook(view, "viewer:selected", %{"id" => draft_id})
      pick(view, "main")
      assert_push_event(view, "viewer:select", %{id: "main"})
      assert has_element?(view, "#tune-tab input[name=wall][value='2']")
      GenServer.stop(view.pid)
    end
  end

  @tag spec: "clay.drafting_views.flip_shows_the_draft"
  test "Main pushes its own scene and keeps Tune on a shared object", ctx do
    {id, draft} = open(ctx, "Lid")
    File.write!(Path.join(draft.dir, "part.scad"), "wall = 6; // [1:8]\ncube(wall);\n")

    assert {:ok, _} =
             Scene.put_object(draft, %{
               "id" => "main",
               "role" => "part",
               "source" => %{"type" => "scad", "file" => "part.scad"}
             })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    view |> element("#command-tune") |> render_click()
    assert has_element?(view, "#tune-tab input[name=wall][value='6']")
    pick(view, "main")
    assert_push_event(view, "viewer:scene", %{"version" => "main-1", "objects" => []})
    assert has_element?(view, "#tab-tune[aria-selected=true]")
    assert has_element?(view, "#tune-tab input[name=wall][value='2']")
  end

  @tag spec: "clay.drafting_views.parameterized_designs_show"
  test "the Draft tab lists its parts and every option with values", ctx do
    {id, _} = open(ctx, "Options")
    {:ok, draft} = Drafts.project(ctx.project, id)

    manifest(draft, "parts", [
      %{
        "id" => "lid",
        "name" => "Lid",
        "role" => "part",
        "bbox" => %{"size" => [63.200001, 60.400002, 120.999]},
        "error" => "Check this edge"
      }
    ])

    item =
      Chat.append(ctx.project, :pad_item, %{
        source: "variants",
        area_id: id,
        area_name: "Options",
        pictures: [],
        options: [
          %{label: "Thin", values: %{wall: 2}},
          %{label: "Wide", values: %{size: [1, 2]}, error: "Did not render"}
        ]
      })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    view |> element("#command-parts") |> render_click()
    assert has_element?(view, "#area-object-lid", "63.2 × 60.4 × 121 mm")
    assert has_element?(view, "#area-object-lid", "Check this edge")
    assert has_element?(view, "#area-option-#{item["id"]}-0", "Thin · wall: 2")

    assert has_element?(
             view,
             "#area-option-#{item["id"]}-1",
             "Wide · size: [1,2] · Did not render"
           )

    element(view, "#area-option-#{item["id"]}-0") |> render_click()
    assert has_element?(view, "#pad-sheet[data-show=true]")
  end

  @tag spec: "clay.drafting_areas.tells_drafts_apart"
  test "reopening a discarded draft keeps its old work in the old chat only", ctx do
    {old, old_project} = open(ctx, "Lid")

    option =
      Chat.append(ctx.project, :pad_item,
        source: "variants",
        summary: "Old lid",
        pictures: [".clay/workpad/old.png"],
        options: [%{"label" => "Old option", "values" => %{"wall" => 1}, "picture" => 0}],
        area_id: old,
        area_name: "Lid"
      )

    refute Tools.call(
             "post_note",
             %{"draft" => old, "kind" => "decision", "text" => "Note on the old lid"},
             ctx.project.id,
             ctx.actor
           ).isError

    note = List.last(Chat.area_items(ctx.project, old, 200))
    Chat.append(ctx.project, :assistant, text: "The old draft's work stays here.")
    refute Tools.call("discard_draft", %{"draft" => old}, ctx.project.id, ctx.actor).isError
    refute File.exists?(old_project.dir)
    {current, _} = open(ctx, "Lid")
    refute current == old
    assert Chat.area_items(ctx.project, current, 200) == []
    assert Chat.area_items(ctx.project, old, 200) == [option, note]

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, current)
    view |> element("#command-parts") |> render_click()
    assert has_element?(view, "#area-empty")
    refute has_element?(view, "[id^=area-option-]")
    view |> element("#area-pad") |> render_click()
    assert has_element?(view, "#pad-sheet[data-show=true]")
    assert has_element?(view, "#pad-sheet .k-empty", "Nothing from this draft yet")
    refute has_element?(view, "#pad-item-#{option["id"]}")
    refute has_element?(view, "#pad-item-#{note["id"]}")
    view |> element("#chapter-detail-close") |> render_click()

    view |> element("#pad-row-activity-#{option["id"]}") |> render_click()
    view |> element("#pad-view-#{old}") |> render_click()
    assert has_element?(view, "#pad-item-#{option["id"]}")
    assert has_element?(view, "#pad-hero .kc-pad-note", "Note on the old lid")
    view |> element("#chapter-detail-close") |> render_click()

    new =
      Chat.append(ctx.project, :pad_item,
        source: "variants",
        pictures: [],
        options: [%{"label" => "New option", "values" => %{"wall" => 2}}],
        area_id: current,
        area_name: "Lid"
      )

    assert has_element?(view, "#area-option-#{new["id"]}-0", "New option · wall: 2")
    refute has_element?(view, "#area-option-#{option["id"]}-0")
    view |> element("#area-option-#{new["id"]}-0") |> render_click()
    assert has_element?(view, "#pad-item-#{new["id"]}")
    refute has_element?(view, "#pad-item-#{note["id"]}")

    refute Tools.call("discard_draft", %{"draft" => current}, ctx.project.id, ctx.actor).isError
    {third, _} = open(ctx, "Lid")
    refute third in [old, current]
    assert Chat.area_items(ctx.project, third, 200) == []
  end

  @tag :openscad
  @tag spec: "clay.drafting_views.swept_draft_renders_again"
  test "a swept draft renders only its own output", ctx do
    {id, draft} = open(ctx, "Swept", false)
    File.write!(Path.join(draft.dir, "lid.scad"), "cube(3);\n")

    {:ok, _} =
      Scene.put_object(draft, %{
        "id" => "lid",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "lid.scad"}
      })

    before = File.read!(Assembly.manifest_path(ctx.project))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    assert has_element?(view, "#viewer[data-area=swept][data-rendering=true]")
    render_async(view, 60_000)
    assert has_element?(view, "#viewer[data-area=swept][data-rendering=false]")
    assert File.regular?(Assembly.manifest_path(draft))
    assert File.read!(Assembly.manifest_path(ctx.project)) == before
  end

  @tag spec: "clay.drafting_views.flip_by_hand_stays"
  test "the back button leaves a draft and holds Main for the turn", ctx do
    {id, _} = open(ctx, "A")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    update(view, id)
    render_patch(view, ~p"/p/#{ctx.project.id}?tab=objects")
    refute has_element?(view, "#viewer[data-area]")
    view |> element("#command-talk") |> render_click()
    update(view, id)
    refute has_element?(view, "#viewer[data-area]")
  end

  @tag spec: "clay.drafting_views.local_only"
  test "hosted never lists drafts and refuses a forged pick", ctx do
    {id, _} = open(ctx, "Hidden")
    hosted = Application.get_env(:clay, :hosted)
    Application.put_env(:clay, :hosted, true)
    on_exit(fn -> Application.put_env(:clay, :hosted, hosted) end)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    refute has_element?(view, "#area-switcher")
    # Hosted mode has no area chips. Fake a pick to prove refusal.
    render_hook(view, "area_pick", %{"area" => id})
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#flash-info", ClayWeb.ChatOnly.hint())
  end

  @tag spec: "clay.drafting_views.reload"
  test "a reload uses the running turn's newest item and forgets a hand flip", ctx do
    {id, _} = open(ctx, "Active")
    {gone, _} = open(ctx, "Gone")
    :ok = Drafts.discard(ctx.project, gone)

    originals =
      Map.new([:claude, :screen_chat, :template_router], &{&1, Application.fetch_env(:clay, &1)})

    on_exit(fn -> restore_env(originals) end)
    Application.put_env(:clay, :screen_chat, false)
    Application.put_env(:clay, :template_router, enabled: false)
    Chat.subscribe(ctx.project.id)
    start_supervised!({Clay.Agent, ctx.project.id})
    start_comment_turn(ctx.project, ctx.project.dir)

    for {area_id, expected} <- [{id, id}, {nil, nil}, {gone, nil}] do
      fields = %{source: "post_note", note: "measurement", text: "Check the wall", pictures: []}
      fields = if area_id, do: Map.put(fields, :area_id, area_id), else: fields
      Chat.append(ctx.project, :pad_item, fields)
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

      if expected do
        assert has_element?(view, "#viewer[data-area='#{expected}']")
        pick(view, "main")
        {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
        assert has_element?(reloaded, "#viewer[data-area='#{expected}']")
        GenServer.stop(reloaded.pid)
      else
        refute has_element?(view, "#viewer[data-area]")
      end

      GenServer.stop(view.pid)
    end

    assert :ok = Clay.Agent.stop_turn(ctx.project.id)
  end

  @tag spec: "clay.drafting_views.chat_keeps_working"
  test "send, answer, comment and stop reach the agent from a draft", ctx do
    {id, _} = open(ctx, "Discuss")

    originals =
      Map.new([:claude, :screen_chat, :template_router], &{&1, Application.fetch_env(:clay, &1)})

    on_exit(fn -> restore_env(originals) end)
    Application.put_env(:clay, :screen_chat, false)
    Application.put_env(:clay, :template_router, enabled: false)
    Chat.subscribe(ctx.project.id)
    start_supervised!({Clay.Agent, ctx.project.id})
    comments_cli(ctx.project.dir, "claude")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    view |> form("#composer-form", text: "Check this draft") |> render_submit()
    assert_receive {:agent, :running}, 5_000
    comment_ready()

    item =
      Chat.append(ctx.project, :pad_item, %{
        source: "post_note",
        note: "measurement",
        text: "Wall is 2 mm",
        pictures: [],
        area_id: id,
        area_name: "Discuss"
      })

    flush_turn(view)
    view |> element("#pad-tile-#{item["id"]}") |> render_click()
    view |> form("#pad-comment-form", comment: %{text: "Use 3 mm"}) |> render_submit()
    assert Enum.any?(Chat.pad_comment_history(ctx.project), &(&1["text"] == "Use 3 mm"))
    view |> element("#composer-stop") |> render_click()
    assert_receive {:agent, :idle}, 5_000

    # Plain Stop parks the unread comment as next without auto-restarting a turn;
    # the next send or answer carries it into the agent.
    refute_receive {:agent, :running}, 200

    refute Tools.call(
             "ask_user",
             %{"question" => "Which wall", "options" => ["Thicker", "Thinner"]},
             ctx.project.id,
             ctx.actor
           ).isError

    render(view)
    view |> element("#open-question [phx-value-answer=Thicker]") |> render_click()
    assert_receive {:agent, :running}, 5_000
    comment_ready()
    prompt_2 = File.read!(Path.join(ctx.project.dir, "comment_prompt_2"))
    assert prompt_2 =~ "Use 3 mm"
    assert prompt_2 =~ "Thicker"
    view |> element("#composer-stop") |> render_click()
    assert_receive {:agent, :idle}, 5_000
    assert has_element?(view, "#viewer[data-area='#{id}']")
  end

  @tag :openscad
  @tag spec: [
         "clay.drafting_views.read_only_tune",
         "clay.drafting_views.parameterized_designs_show"
       ]
  test "real draft parameter and variants calls update Tune and the latest options", ctx do
    {id, draft} = open(ctx, "Lid")
    File.write!(Path.join(draft.dir, "lid.scad"), "wall = 2; // [1:1:8]\ncube([10,10,wall]);\n")

    {:ok, _} =
      Scene.put_object(draft, %{
        "id" => "lid",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => "lid.scad"}
      })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, id)
    view |> element("#command-tune") |> render_click()

    result =
      Tools.call(
        "set_params",
        %{"draft" => id, "object" => "lid", "values" => %{"wall" => 3}},
        ctx.project.id,
        ctx.actor
      )

    refute result.isError, inspect(result)
    assert has_element?(view, "#tune-tab input[name=wall][value='3']")
  end

  @tag spec: "clay.drafting_views.typing_is_left_alone"
  test "following keeps the composer's pending text and Chat tab", ctx do
    {id, _} = open(ctx, "A")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_hook(view, "send_when_attached", %{"text" => "Keep these words", "count" => 1})
    running(view)
    update(view, id)
    assert has_element?(view, "#viewer[data-area=a]")
    assert has_element?(view, "#tab-chat[aria-selected=true]")
    assert has_element?(view, "#composer[name=text]", "Keep these words")
  end

  @tag spec: "clay.drafting_views.holds"
  test "an open picture sheet stays open while the canvas follows", ctx do
    {a, _} = open(ctx, "A")
    {b, _} = open(ctx, "B")

    item =
      Chat.append(ctx.project, :pad_item, %{
        source: "post_note",
        note: "measurement",
        text: "Wall is 2 mm",
        pictures: [],
        area_id: a,
        area_name: "A"
      })

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#pad-row-activity-#{item["id"]}") |> render_click()
    running(view)
    update(view, b)
    assert has_element?(view, "#viewer[data-area=b]")
    assert has_element?(view, "#pad-sheet[data-show=true]")
    assert has_element?(view, "#pad-comment-form")
  end

  @tag spec: "clay.drafting_views.follows_the_agent"
  test "parallel calls show the first ready render and a pull does not move another page", ctx do
    {a, _} = open(ctx, "A")
    {b, _} = open(ctx, "B")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)

    result =
      Tools.call(
        "copy_objects",
        %{"from" => "main", "to" => b, "objects" => ["main"]},
        ctx.project.id,
        ctx.actor
      )

    refute result.isError, inspect(result)
    refute has_element?(view, "#viewer[data-area]")
    send(view.pid, {:area, :working, a})
    send(view.pid, {:area, :working, b})
    send(view.pid, {:area, :updated, a})
    render(view)
    assert has_element?(view, "#viewer[data-area=a]")
    assert has_element?(view, "#area-b [style*='--k-agent']")
  end

  @tag :fix1
  @tag spec: "clay.drafting_views.live_updates"
  test "L5 malformed draft chips and updates report the load error without breaking the page",
       ctx do
    {healthy, healthy_project} = open(ctx, "Healthy")

    for {object, index} <-
          Enum.with_index([
            %{"id" => "x", "role" => "part", "source" => "abc"},
            %{"id" => %{"bad" => 1}, "role" => "part", "source" => %{}}
          ]) do
      {id, draft} = open(ctx, "Bad #{index}", rem(index, 2) == 0)
      File.write!(Scene.path(draft), Jason.encode!(%{version: 1, objects: [object]}))
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
      pick(view, id)
      assert has_element?(view, "#area-main[aria-pressed=true]")
      assert has_element?(view, "#flash-error", "This draft won't load")
      before = File.read(Scene.path(ctx.project))

      for {tool, args} <- [
            {"scene", %{"draft" => id}},
            {"look", %{"draft" => id}},
            {"copy_objects", %{"from" => id, "to" => "main", "objects" => ["x"]}},
            {"copy_objects", %{"from" => "main", "to" => id, "objects" => ["main"]}}
          ] do
        result = Tools.call(tool, args, ctx.project.id, ctx.actor)
        assert result.isError, inspect(result)
        assert Enum.any?(result.content, &(&1[:text] && &1.text =~ "won't load"))
      end

      assert File.read(Scene.path(ctx.project)) == before
      pick(view, healthy)
      assert has_element?(view, "#area-#{healthy}[aria-pressed=true]")
    end

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    pick(view, healthy)

    File.write!(
      Scene.path(healthy_project),
      ~s|{"version":1,"objects":[{"id":"x","role":"part","source":"abc"}]}|
    )

    # The corrupted scene has no chip for x. Fake a stale Tune pick to prove refusal.
    render_hook(view, "tune_pick", %{"id" => "x"})
    assert has_element?(view, "#flash-error", "This draft won't load")
    update(view, healthy)
    assert has_element?(view, "#flash-error", "This draft won't load")
    pick(view, "main")
    assert has_element?(view, "#area-main[aria-pressed=true]")
  end

  for backend <- ~w(claude codex) do
    @tag spec: "clay.drafting_views.chat_keeps_working"
    test "fix 1: #{backend} receives the shown draft without changing the person's chat words",
         ctx do
      backend = unquote(backend)
      {id, _} = open(ctx, "Hinge")

      originals =
        Map.new(
          [:claude, :codex, :screen_chat, :template_router],
          &{&1, Application.fetch_env(:clay, &1)}
        )

      on_exit(fn -> restore_env(originals) end)
      Application.put_env(:clay, :screen_chat, false)
      Application.put_env(:clay, :template_router, enabled: false)
      Projects.update(ctx.project, agent_backend: backend)
      Chat.subscribe(ctx.project.id)
      start_supervised!({Clay.Agent, ctx.project.id})
      comments_cli(ctx.project.dir, backend)
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
      context = "[The person is looking at draft Hinge (id: #{id}) in the 3D view.]"

      for {{target, event, text}, turn} <-
            Enum.with_index(
              [
                {"main", "send", "Keep Main as it is"},
                {id, "send", "Make this thicker"},
                {id, "answer", "Use this one"},
                {id, "quick", "Make it printable"}
              ],
              1
            ) do
        pick(view, target)

        if event == "answer" do
          refute Tools.call(
                   "ask_user",
                   %{"question" => "Which draft", "options" => [text, "Keep Main"]},
                   ctx.project.id,
                   ctx.actor
                 ).isError

          render(view)
          view |> element("[phx-value-answer='#{text}']") |> render_click()
        else
          if event == "quick",
            do:
              view |> element("[phx-click=quick][phx-value-prompt='#{text}']") |> render_click(),
            else: view |> form("#composer-form", text: text) |> render_submit()
        end

        assert_receive {:agent, :running}, 5_000
        comment_ready()
        prompt = File.read!(Path.join(ctx.project.dir, "comment_prompt_#{turn}"))
        assert prompt =~ text
        if target == "main", do: refute(prompt =~ context), else: assert(prompt =~ context)
        assert_receive {:chat, %{"kind" => "user", "text" => ^text}}, 5_000
        refute has_element?(view, "#chat .kc-user", context)
        view |> element("#composer-stop") |> render_click()
        assert_receive {:agent, :idle}, 5_000
        render(view)
      end
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_views.holds"
  test "fix 4: a Main edit holds the view for the turn while watching Tune still follows", ctx do
    {id, _} = open(ctx, "A")
    matrix = Clay.Scene.Math.from_transform(%{"translate" => [10, 0, 0]})

    for {event, params} <- [
          {"param", %{"_target" => ["wall"], "wall" => "7"}},
          {"object_change",
           %{"object_id" => "main", "_target" => ["name"], "name" => "Main part"}},
          {"viewer:moved", %{"id" => "main", "matrix" => matrix}}
        ] do
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=tune")
      running(view)

      case event do
        "param" ->
          view
          |> form("#tune-tab form", wall: params["wall"])
          |> render_change(%{"_target" => ["wall"]})

        "object_change" ->
          view |> element("#command-parts") |> render_click()
          view |> element("#row-main [phx-click=select]") |> render_click()

          view
          |> form("#object-form-main", name: params["name"])
          |> render_change(%{"_target" => ["name"]})

          view |> element("#command-tune") |> render_click()

        "viewer:moved" ->
          # The viewer hook sends the transform matrix.
          render_hook(view, event, params)
      end

      render_async(view, 60_000)

      case event do
        "param" ->
          assert Enum.find(Clay.Studio.params(ctx.project, "main"), &(&1.name == "wall")).value ==
                   7

        "object_change" ->
          assert Scene.get(Scene.load(ctx.project), "main").name == "Main part"

        "viewer:moved" ->
          assert Scene.get(Scene.load(ctx.project), "main").transform["translate"] == [10, 0, 0]
      end

      update(view, id)
      refute has_element?(view, "#viewer[data-area]")
      assert has_element?(view, "#tab-tune[aria-selected=true]")

      if event == "param" do
        view |> form("#tune-tab form", wall: "8") |> render_change(%{"_target" => ["wall"]})
        render_async(view, 60_000)
        assert Enum.find(Clay.Studio.params(ctx.project, "main"), &(&1.name == "wall")).value == 8
      end

      send(view.pid, {:agent, :idle})
      running(view)
      update(view, id)
      assert has_element?(view, "#viewer[data-area='#{id}']")
      GenServer.stop(view.pid)
    end

    {:ok, watching, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=tune")
    running(watching)
    update(watching, id)
    assert has_element?(watching, "#viewer[data-area='#{id}']")
    before = File.read!(Path.join(ctx.project.dir, "main.scad"))
    # No editable Tune form exists in a draft. Fake an edit to prove refusal.
    render_hook(watching, "param", %{"_target" => ["wall"], "wall" => "4"})
    assert has_element?(watching, "#flash-info", "Edit in Main")
    assert File.read!(Path.join(ctx.project.dir, "main.scad")) == before
  end

  @tag spec: "clay.drafting_views.show_user"
  test "fix 7: show_user respects Main holds and shows the draft after they end", ctx do
    {id, _} = open(ctx, "A")

    for held <- ~w(history objects media) do
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
      running(view)

      if held == "history",
        do: view |> element("#menu-history") |> render_click(),
        else:
          view
          |> element("#command-#{if held == "objects", do: "parts", else: held}")
          |> render_click()

      result =
        Tools.call("show_user", %{"draft" => id, "view" => "front"}, ctx.project.id, ctx.actor)

      refute result.isError
      assert Enum.any?(result.content, &String.contains?(&1[:text] || "", "view stayed"))
      refute has_element?(view, "#viewer[data-area]")
      refute_push_event(view, "viewer:show", _)

      if held == "history" do
        assert has_element?(view, "#history-sheet[data-show=true]")
        view |> element("#history-close") |> render_click()
      else
        assert has_element?(view, "#tab-#{held}[aria-selected=true]")
        view |> element("#command-talk") |> render_click()
      end

      result =
        Tools.call("show_user", %{"draft" => id, "view" => "front"}, ctx.project.id, ctx.actor)

      refute result.isError
      assert has_element?(view, "#viewer[data-area='#{id}']")
      assert has_element?(view, "#tab-chat[aria-selected=true]")
      assert_push_event(view, "viewer:show", %{"camera" => _})
      GenServer.stop(view.pid)
    end
  end

  @tag :openscad
  @tag spec: "clay.drafting_views.swept_draft_renders_again"
  test "fix 9: a person's render claims neither agent work nor an empty draft", ctx do
    {other, _} = open(ctx, "Agent work")

    for status <- [:idle, :running] do
      {id, draft} = open(ctx, "Inspect #{status}", false)
      File.write!(Path.join(draft.dir, "part.scad"), "cube(3);\n")

      {:ok, _} =
        Scene.put_object(draft, %{
          "id" => "part",
          "name" => "Draft part",
          "role" => "part",
          "source" => %{"type" => "scad", "file" => "part.scad"}
        })

      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=objects")

      if status == :running do
        running(view)
        send(view.pid, {:area, :working, other})
        render(view)
      end

      snapshot = pick(view, id) |> LazyHTML.from_fragment()

      assert LazyHTML.query(snapshot, "#area-rendering") |> LazyHTML.attribute("id") == [
               "area-rendering"
             ]

      assert LazyHTML.query(snapshot, "#area-empty") |> LazyHTML.attribute("id") == []
      refute has_element?(view, "#area-#{id} [style*='--k-agent']")
      render_async(view, 60_000)
      assert has_element?(view, "#area-object-part", "Draft part")
      refute has_element?(view, "#area-rendering")
      refute has_element?(view, "#area-empty")
      pick(view, "main")
      refute has_element?(view, "#area-#{id} [style*='--k-agent']")
      if status == :running, do: assert(has_element?(view, "#area-#{other} [style*='--k-agent']"))
      GenServer.stop(view.pid)
    end
  end

  @tag spec: [
         "clay.print_flow.source",
         "clay.drafting_views.controls_hidden",
         "clay.drafting_views.read_only_on_the_server"
       ]
  test "Print defaults to Main after follow and the draft after a manual pick", ctx do
    {id, _draft} = open(ctx, "Print lid")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)
    update(view, id)
    assert has_element?(view, "#viewer[data-area='#{id}']")
    assert has_element?(view, "#print-button", "Print")
    view |> element("#print-button") |> render_click()
    assert has_element?(view, "#print-source-picker option[value=main][selected]")
    view |> element("#command-talk") |> render_click()
    pick(view, id)
    before = History.fingerprint(ctx.project)
    source_before = hashes(Drafts.project(ctx.project, id) |> elem(1))
    view |> element("#print-button") |> render_click()
    assert has_element?(view, "#print-source-picker option[value='#{id}'][selected]")
    assert has_element?(view, "#print-source-picker option[value='#{id}']", "Print lid")
    Oban.drain_queue(queue: :exports)
    render(view)
    assert has_element?(view, "#export-failed", "no parts")
    assert History.fingerprint(ctx.project) == before
    assert hashes(Drafts.project(ctx.project, id) |> elem(1)) == source_before
    # Fake an option that the source picker never offers.
    render_hook(view, "print_source", %{"source" => "../foreign"})
    assert has_element?(view, "#print-source-picker option[value='#{id}'][selected]")
  end

  @tag spec: ["clay.print_flow.source", "clay.drafting_rule.new_project_stays_empty_until_a_copy"]
  test "Print remains reachable before the first landing", ctx do
    Scene.save(ctx.project, %Scene{})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#print-button", "Print")
    view |> element("#print-button") |> render_click()
    assert has_element?(view, "#print-source-picker option[value=main][selected]")
    Oban.drain_queue(queue: :pipeline)
    assert has_element?(view, "#plates-failed", "no parts")
  end

  @tag :openscad
  @tag spec: ["clay.print_flow.source", "clay.print_flow.scope"]
  test "a scoped Print URL reloads its exact package after a later export and source expiry",
       ctx do
    {id, draft} = open(ctx, "Pinned print", false)
    File.write!(Path.join(draft.dir, "lid.scad"), "cube([23, 17, 4]);")

    Scene.save(
      draft,
      Scene.from_map(%{
        "objects" => [
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "lid.scad"},
            "print" => %{"rotate" => [0, 0, 0]}
          }
        ]
      })
    )

    assert {:ok, first} = Clay.Export.run(ctx.project, source: id, slice: false)
    path = ~p"/p/#{ctx.project.id}?#{%{tab: "print", source: id, export: first["export_id"]}}"
    {:ok, view, _} = live(ctx.conn, path)
    assert has_element?(view, "#print-source-picker option[value='#{id}'][selected]")
    assert has_element?(view, "a[href*='#{first["export_id"]}']", "Download print file")

    assert_push_event(view, "viewer:scene", %{
      "version" => version,
      "objects" => [%{"id" => "lid", "url" => url}]
    })

    assert version == first["export_id"]
    assert url =~ first["export_id"]
    assert Clay.Jobs.list(ctx.project.id) == []
    # This pinned package has no Retry control. Fake a stale component event.
    view |> with_target("#export-body") |> render_click("export_again", %{})
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :exports)
    retried = Clay.Export.last_source(ctx.project, id)
    assert retried["export_id"] != first["export_id"]
    assert has_element?(view, "a[href*='#{retried["export_id"]}']", "Download print file")

    expected_path =
      ~p"/p/#{ctx.project.id}?#{%{tab: "print", source: id, export: retried["export_id"]}}"

    assert_patch(view, expected_path, 5_000)
    GenServer.stop(view.pid)
    assert :ok = Drafts.discard(ctx.project, id)
    {:ok, reloaded, _} = live(ctx.conn, path)
    assert has_element?(reloaded, "a[href*='#{first["export_id"]}']", "Download print file")
    GenServer.stop(reloaded.pid)

    File.write!(
      Path.join(Clay.Export.package_dir(ctx.project, first["export_id"]), "report.json"),
      "tampered"
    )

    {:ok, corrupt, _} = live(ctx.conn, path)
    refute has_element?(corrupt, "a[href*='#{retried["export_id"]}']")
    refute has_element?(corrupt, "a", "Download print file")
    assert has_element?(corrupt, "[role=status]", "missing or changed")
    assert [%{id: job_id}] = Clay.Jobs.list(ctx.project.id)
    assert job_id == retried["job_id"]
  end

  @tag :openscad
  @tag spec: [
         "clay.print_flow.source",
         "clay.print_flow.scope",
         "clay.drafting_views.controls_hidden",
         "clay.drafting_views.read_only_on_the_server"
       ]
  test "retained Print packages protect matching Main objects after discard and restore Main on exit",
       ctx do
    scene =
      Scene.from_map(%{
        "objects" => [
          %{
            "id" => "lid",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "lid.scad"},
            "print" => %{"rotate" => [0, 0, 0]}
          }
        ]
      })

    File.write!(Path.join(ctx.project.dir, "lid.scad"), "cube([10, 10, 10]);")
    Scene.save(ctx.project, scene)
    assert {:ok, _} = Assembly.render(ctx.project, views: false)
    main_manifest = Assembly.manifest(ctx.project)
    {id, draft} = open(ctx, "Retained lid", false)
    File.write!(Path.join(draft.dir, "lid.scad"), "cube([23, 17, 4]);")
    Scene.save(draft, scene)
    assert {:ok, report} = Clay.Export.run(ctx.project, source: id, slice: false)
    path = ~p"/p/#{ctx.project.id}?#{%{tab: "print", source: id, export: report["export_id"]}}"
    before = History.fingerprint(ctx.project)
    main_scene = Scene.load(ctx.project)
    matrix = Clay.Scene.Math.from_transform(%{"translate" => [40, 0, 0]})

    # Exercise live-source entry, discard while open, and every exit after a pinned reload.
    {:ok, current, _} = live(ctx.conn, path)
    assert has_element?(current, "#viewer[data-area='#{id}']")

    # The pinned package has no mutation controls. Fake edits to prove refusal.
    for {event, params} <- [
          {"viewer:moved", %{"id" => "lid", "matrix" => matrix}},
          {"toggle_visible", %{"id" => "lid"}},
          {"delete", %{"id" => "lid"}},
          {"scene_reset", %{}}
        ] do
      render_hook(current, event, params)
      assert History.fingerprint(ctx.project) == before, event
      assert Scene.load(ctx.project) == main_scene, event
      assert has_element?(current, "#viewer[data-area='#{id}']"), event
    end

    assert :ok = Drafts.discard(ctx.project, id)
    assert has_element?(current, "#viewer[data-area='#{id}']")
    GenServer.stop(current.pid)

    for exit <- [:tab, :main, :url, :source] do
      {:ok, view, _} = live(ctx.conn, path)
      assert_push_event(view, "viewer:scene", %{"version" => initial_version})
      assert initial_version == report["export_id"]
      render_hook(view, "viewer:moved", %{"id" => "lid", "matrix" => matrix})
      assert History.fingerprint(ctx.project) == before
      assert Scene.load(ctx.project) == main_scene
      assert has_element?(view, "#viewer[data-area='#{id}']")
      assert_push_event(view, "viewer:scene", %{"version" => version})
      assert version == report["export_id"]

      if exit == :tab do
        # Fake mutations absent from the pinned package, including an unknown event.
        for {event, params} <- [
              {"object_change",
               %{"object_id" => "lid", "_target" => ["name"], "name" => "Changed"}},
              {"toggle_visible", %{"id" => "lid"}},
              {"delete", %{"id" => "lid"}},
              {"param", %{"_target" => ["wall"], "wall" => "7"}},
              {"plates_arrange", %{}},
              {"scene_reset", %{}},
              {"future_mutation", %{}}
            ] do
          render_hook(view, event, params)
          assert has_element?(view, "#flash-info", "Edit in Main"), event
          assert History.fingerprint(ctx.project) == before, event
          assert Scene.load(ctx.project) == main_scene, event
        end
      end

      assert has_element?(view, "a[href*='#{report["export_id"]}']", "Download print file")

      [download] =
        view
        |> element("a[href*='#{report["export_id"]}']", "Download print file")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      assert response(get(ctx.conn, download), 200) != ""

      case exit do
        :tab -> view |> element("#command-parts") |> render_click()
        :main -> pick(view, "main")
        :url -> render_patch(view, ~p"/p/#{ctx.project.id}?tab=objects")
        :source -> view |> form("#print-source", source: "main") |> render_change()
      end

      refute has_element?(view, "#viewer[data-area]")
      assert_push_event(view, "viewer:scene", ^main_manifest)
      assert History.fingerprint(ctx.project) == before
      assert Scene.load(ctx.project) == main_scene
      GenServer.stop(view.pid)
    end

    {:ok, main, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=objects")
    render_hook(main, "viewer:moved", %{"id" => "lid", "matrix" => matrix})
    assert Scene.get(Scene.load(ctx.project), "lid").transform["translate"] == [40, 0, 0]
  end

  defp director_turn(ctx) do
    original = Application.fetch_env(:clay, :claude)
    on_exit(fn -> restore_env(%{claude: original}) end)
    Chat.subscribe(ctx.project.id)
    start_supervised!({Clay.Agent, ctx.project.id})
    start_comment_turn(ctx.project, ctx.project.dir, "claude", "Draw a review cube")
    context = Clay.Workpad.studio_context(ctx.project)
    assert %{"id" => turn} = Enum.find(Chat.history(ctx.project), &(&1["kind"] == "turn_start"))
    assert context.turn_id == turn
    context
  end

  defp director_socket(view), do: :sys.get_state(view.pid).socket

  defp director_page(view, turn, feed, kind) do
    assert_push_event(view, "studio:cues", %{turn_id: ^turn} = page, 2_000)

    if Enum.any?(page.cues, &(&1.kind == kind and &1.feed_id == feed)) do
      page
    else
      render_hook(view, "studio_ack", %{turn_id: turn, through_seq: page.through_seq})
      director_page(view, turn, feed, kind)
    end
  end

  defp assert_director_page(view, turn, feed, kind) do
    page = director_page(view, turn, feed, kind)
    socket = director_socket(view)
    state = ClayWeb.Project.Live.Feeds.director_state(socket)
    assert state.turn_id == turn
    assert Map.has_key?(socket.assigns.director_generations, feed)
    assert Enum.any?(page.cues, &(&1.kind == kind and &1.feed_id == feed))

    script = """
    import assert from 'node:assert/strict';
    import {Director} from './assets/js/studio/director.js';
    const [state, page, feed] = JSON.parse(process.argv[1]);
    const shots = [];
    const d = new Director({viewer: {cancelCamera() {}, show(v) {shots.push(v)}}, send() {}});
    d.update(state); d.cuePage(page);
    assert.ok(d.generations.has(feed));
    assert.equal(shots.length, 1);
    d.destroy();
    """

    assert {_, 0} =
             System.cmd("node", [
               "--input-type=module",
               "-e",
               script,
               Jason.encode!([state, page, feed])
             ])

    render_hook(view, "studio_ack", %{turn_id: turn, through_seq: page.through_seq})
  end

  @tag spec: [
         "clay.studio_director.authority",
         "clay.studio_cues.owner_bridge",
         "clay.studio_director.handoff"
       ]
  test "saved Agent turn identities admit Workpad pages on live and remounted directors", ctx do
    {:ok, first, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    context = director_turn(ctx)
    activity = Clay.Agent.activity(ctx.project.id)
    assert activity["turn"] != context.turn_id
    render(first)
    # Drain any phase page, then explicitly resume after publishing the real producer cue.
    :ok = Clay.Workpad.studio_emit(context, :part_completed, ["cube"], %{h: "cube-mesh"})
    render_hook(first, "studio_resume", %{})
    assert_director_page(first, context.turn_id, "main", :part_completed)
    {:ok, second, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert_director_page(second, context.turn_id, "main", :part_completed)
    assert :ok = Clay.Agent.stop_turn(ctx.project.id)
  end

  @tag :clay_py
  @tag spec: [
         "clay.studio_director.authority",
         "clay.studio_director.default_each_turn",
         "clay.studio_cues.owner_bridge"
       ]
  test "the production review-cube sheet and part use one routed director feed", ctx do
    context = director_turn(ctx)
    {id, draft} = open(ctx, "Review cube", false)
    assert id == "review-cube"
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    args = %{
      "draft" => id,
      "title" => "Review cube",
      "views" => [
        %{"name" => "Plan", "shapes" => [%{"type" => "rect", "at" => [0, 0], "size" => [20, 20]}]}
      ]
    }

    refute Tools.call("draw_sheet", args, ctx.project.id, ctx.actor).isError
    render_hook(view, "studio_resume", %{})
    feed = "draft:" <> id
    assert_director_page(view, context.turn_id, feed, :sheet)
    assert has_element?(view, "#viewer[data-area='#{id}']")
    identity = %{"project_id" => ctx.project.id, "turn_id" => context.turn_id, "feed_id" => feed}
    # No client sends feed_pick. Fake the legacy protocol to check its retained contract.
    render_hook(view, "feed_pick", identity)
    assert_push_event(view, "studio:state", %{feed_id: ^feed, held: true})
    render_hook(view, "release", identity)
    part = Clay.Workpad.studio_render(draft)
    :ok = Clay.Workpad.studio_emit(part, :part_completed, ["cube"], %{h: "cube-mesh"})
    render_hook(view, "studio_resume", %{})
    assert_director_page(view, context.turn_id, feed, :part_completed)
    socket = director_socket(view)

    foreign_dir = Path.join(Path.dirname(ctx.project.dir), "foreign-director")
    File.mkdir_p!(foreign_dir)
    File.write!(Path.join(foreign_dir, "main.scad"), "cube(10);\n")
    foreign = Projects.get!("foreign-director")
    {:ok, foreign_draft} = Drafts.open(foreign, "Foreign cube")

    for invalid <- ["draft:" <> foreign_draft["id"], id, "draft:../review-cube"] do
      assert {:reply, %{ok: false}, ^socket} =
               ClayWeb.Project.Live.Feeds.handle_project_event(
                 "feed_pick",
                 %{identity | "feed_id" => invalid},
                 socket
               )
    end

    assert :ok = Clay.Agent.stop_turn(ctx.project.id)
  end

  @tag spec: [
         "clay.studio_director.authority",
         "clay.studio_composition.event_contract",
         "clay.studio_director.touch_holds",
         "clay.studio_director.handoff",
         "clay.studio_director.default_each_turn",
         "clay.drafting_views.show_user",
         "clay.studio_director.framing"
       ]
  test "director identity, same-feed hold and Resume are server authoritative", ctx do
    {id, _} = open(ctx, "Director")
    {other, _} = open(ctx, "Latest")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    running(view)

    render_hook(view, "hold", %{
      "project_id" => ctx.project.id,
      "turn_id" => nil,
      "feed_id" => "main"
    })

    send(
      view.pid,
      {:agent_activity, %{"turn_id" => "asked", "phase" => "thinking", "tokens" => 100}}
    )

    render(view)
    update(view, id)
    refute has_element?(view, "#viewer[data-area]")
    assert_push_event(view, "studio:state", %{turn_id: "asked", held: true})

    identity = %{
      "project_id" => ctx.project.id,
      "turn_id" => "asked",
      "feed_id" => "draft:" <> id
    }

    # No client sends feed_pick. Fake the legacy protocol to check its retained contract.
    render_hook(view, "feed_pick", identity)
    assert has_element?(view, "#viewer[data-area='#{id}']")
    render_hook(view, "release", identity)
    render_hook(view, "hold", identity)
    ref = make_ref()
    send(view.pid, {:show_user, %{"area" => id, "camera" => %{"elevation" => 80}}, self(), ref})
    assert_receive {:stayed, ^ref}, 2_000
    # A second target while held must be remembered for Resume.
    update(view, other)

    for bad <- [
          Map.put(identity, "project_id", "foreign"),
          Map.put(identity, "turn_id", "old"),
          Map.put(identity, "feed_id", "../foreign")
        ] do
      render_hook(view, "release", bad)
      assert has_element?(view, "#viewer[data-area='#{id}']")
    end

    render_hook(view, "release", identity)
    assert has_element?(view, "#viewer[data-area='#{other}']")
    render_hook(view, "hold", %{identity | "feed_id" => "draft:" <> other})
    send(view.pid, {:agent_activity, %{"turn_id" => "next", "phase" => "thinking"}})
    update(view, id)
    assert has_element?(view, "#viewer[data-area='#{id}']")
    assert_push_event(view, "studio:state", %{turn_id: "next", held: false})
    assert has_element?(view, "#tab-chat[aria-selected=true]")
  end

  @tag spec: [
         "clay.studio_director.handoff",
         "clay.drafting_views.reload",
         "clay.studio_director.authority"
       ]
  test "a second LiveView restores a validated same-turn hold and rejects foreign recovery",
       ctx do
    {id, _} = open(ctx, "Held")
    {latest, _} = open(ctx, "Live")
    original = Application.fetch_env(:clay, :claude)
    on_exit(fn -> restore_env(%{claude: original}) end)
    Chat.subscribe(ctx.project.id)
    start_supervised!({Clay.Agent, ctx.project.id})
    start_comment_turn(ctx.project, ctx.project.dir, "claude", "Compare two options")
    turn = Clay.Workpad.studio_context(ctx.project).turn_id

    Chat.append(ctx.project, :pad_item,
      source: "look",
      pictures: [],
      area_id: latest,
      area_name: "Live"
    )

    {:ok, first, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    identity = %{"project_id" => ctx.project.id, "turn_id" => turn, "feed_id" => "draft:" <> id}
    # No client sends feed_pick. Fake the legacy protocol to check its retained contract.
    render_hook(first, "feed_pick", identity)

    for {project, saved_turn, expected} <- [
          {ctx.project.id, turn, id},
          {"foreign", turn, latest},
          {ctx.project.id, "old", latest}
        ] do
      hold =
        Jason.encode!(%{project: project, turn: saved_turn, area: "draft:" <> id, held: true})

      conn = put_connect_params(ctx.conn, %{"area_hold" => hold})
      {:ok, second, _} = live(conn, ~p"/p/#{ctx.project.id}")
      assert has_element?(second, "#viewer[data-area='#{expected}']")
      update(second, latest)
      assert has_element?(second, "#viewer[data-area='#{expected}']")
      GenServer.stop(second.pid)
    end

    assert :ok = Clay.Agent.stop_turn(ctx.project.id)
  end

  @tag spec: [
         "clay.studio_director.rate",
         "clay.studio_director.captions",
         "clay.studio_director.reduced_motion",
         "clay.drafting_rule.thinking_progress"
       ]
  test "the production director obeys its clock, captions and still-frame protocol" do
    {output, rc} =
      System.cmd("node", ["--test", "assets/viewer-test/director.test.mjs"],
        stderr_to_stdout: true
      )

    assert rc == 0, output
  end
end
