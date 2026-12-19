defmodule ClayWeb.ComparisonLiveTest do
  # shared: application config eval_scenarios_dir, hosted, screen_chat, template_router and related settings is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :integration
  import Phoenix.LiveViewTest
  import Clay.FakeAgentCLI
  use Oban.Testing, repo: Clay.Repo

  alias Clay.{Assembly, Chat, History, Project, Projects, Proposals, Repo, Scene}
  alias Clay.Proposals.Outcome
  alias ClayWeb.Project.Compare

  setup :register_and_log_in_local_owner

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "clay-screens-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    original =
      Map.new(
        [
          :workspace,
          :claude,
          :codex,
          :screen_chat,
          :template_router,
          :eval_scenarios_dir,
          :hosted
        ],
        &{&1, Application.fetch_env(:clay, &1)}
      )

    Application.put_env(:clay, :workspace, root)
    Application.put_env(:clay, :screen_chat, false)
    Application.put_env(:clay, :template_router, enabled: false)
    Application.put_env(:clay, :eval_scenarios_dir, Path.join(root, "evals"))
    fake_codex(root, codex_done(12, 4))

    fake_claude(
      root,
      ~S|case "$1 $2" in "auth status") echo '{"loggedIn":true}'; exit 0 ;; esac|,
      agent_turn("claude", [], "A small cube.")
    )

    {:ok, project} = Projects.create("Compare test")
    :ok = Scene.save(project, %Scene{})
    manifest(project, "parent")
    existing_agents = MapSet.new(DynamicSupervisor.which_children(Clay.AgentSup), &elem(&1, 1))

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Clay.AgentSup),
          !MapSet.member?(existing_agents, pid),
          do: DynamicSupervisor.terminate_child(Clay.AgentSup, pid)

      History.settle()
      restore_env(original)
      File.rm_rf(root)
    end)

    %{project: project, root: root}
  end

  defp lineup,
    do: [
      %{backend: "claude", model: nil, effort: nil},
      %{backend: "codex", model: nil, effort: nil}
    ]

  defp form_lineup do
    Map.new(Enum.with_index(lineup()), fn {p, i} ->
      {to_string(i), %{"backend" => p.backend, "model" => ""}}
    end)
  end

  defp create_round(project, opts \\ []) do
    Chat.subscribe(project.id)

    if Keyword.get(opts, :dispatch, false) do
      {:ok, round} = Proposals.start(project, "A slim case for six vials", lineup())

      for proposal <- round.proposals do
        Chat.subscribe(proposal.project_id)
      end

      settle_round(project, round.id)

      for proposal <- round.proposals do
        case Registry.lookup(Clay.AgentRegistry, proposal.project_id) do
          [{pid, _}] -> DynamicSupervisor.terminate_child(Clay.AgentSup, pid)
          [] -> :ok
        end
      end

      Proposals.round(project, round.id)
    else
      round = Clay.ProposalFixtures.round!(project, "A slim case for six vials")
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

      for proposal <- round.proposals do
        Chat.subscribe(proposal.project_id)

        metrics =
          Map.merge(proposal.metrics || %{}, %{
            "started_at" => now,
            "finished_at" => now,
            "seconds" => 1.0,
            "parts" => 0
          })

        proposal
        |> Ecto.Changeset.change(state: :done, metrics: metrics)
        |> Repo.update!()
      end

      Proposals.round(project, round.id)
    end
  end

  defp settle_round(project, id) do
    round = Proposals.round(project, id)

    settled? =
      Enum.all?(round.proposals, fn p ->
        p.state in [:done, :failed, :stopped] and
          not is_nil(p.metrics["started_at"]) and Clay.Jobs.list(p.project_id) != []
      end)

    unless settled? do
      receive do
        _event -> settle_round(project, id)
      after
        30_000 -> flunk("The proposal did not settle")
      end
    end
  end

  defp manifest(project, version, objects \\ []) do
    File.mkdir_p!(Project.path(project, "out"))
    data = %{"version" => version, "objects" => objects, "negatives" => [], "collisions" => []}
    File.write!(Assembly.manifest_path(project), Jason.encode!(data))
    data
  end

  defp ready(proposal, state \\ :done, measured \\ %{}) do
    proposal = %{Repo.reload!(proposal) | project: proposal.project}

    part =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "name" => "Small cube",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}
      })

    :ok = Scene.save(proposal.project, %Scene{objects: [part]})
    File.mkdir_p!(Project.path(proposal.project, "out"))
    File.write!(Project.path(proposal.project, "out/cube.stl"), "proposal mesh")
    url = Project.url(proposal.project, Project.path(proposal.project, "out/cube.stl"))

    manifest(proposal.project, "proposal", [
      %{"id" => "cube", "name" => "Small cube", "role" => "part", "url" => url}
    ])

    metrics = %{
      "parts" => 1,
      "changed" => ["cube"],
      "uncopied" => [],
      "minutes" => 2.5,
      "cost_usd" => 0.12,
      "tokens" => 120,
      "payer" => "api_key",
      "pricing_basis" => "Reference rates",
      "tool_calls" => 7,
      "checks" => %{"pass" => 2, "warn" => 1, "fail" => 0},
      "summary" => "A slim box with room for six vials."
    }

    metrics = Map.merge(metrics, measured)
    metrics = Map.put_new(metrics, "first_run", Map.put(metrics, "state", Atom.to_string(state)))

    Repo.update!(Ecto.Changeset.change(proposal, state: state, failure: nil, metrics: metrics))
  end

  defp hold_main(project, kind) do
    owner = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           work = fn ->
             send(owner, {:main_held, self()})

             receive do
               :release -> :ok
             end
           end

           case kind do
             :render -> Assembly.while_idle(project, work)
             :history -> History.hold(project, "user", fn _save -> work.() end)
           end
         end},
        id: make_ref()
      )

    on_exit(fn -> send(pid, :release) end)
    assert_receive {:main_held, ^pid}, 30_000
    pid
  end

  defp flush_project_changes do
    receive do
      {:project, :changed} -> flush_project_changes()
    after
      0 -> :ok
    end
  end

  defp await_pick(project, id, state \\ "picked") do
    round = Proposals.round(project, id)

    case round.pick_state do
      ^state ->
        round

      "failed" ->
        flunk(round.pick_error)

      _ ->
        receive do
          {:round, ^id} -> await_pick(project, id, state)
        after
          30_000 -> flunk("The pick did not finish")
        end
    end
  end

  @tag spec: [
         "agents.proposals_multicam.start",
         "agents.proposals_multicam.shared_camera",
         "clay.studio_cues.owner_bridge",
         "clay.studio_shell.floating"
       ]
  test "Multicam projects fork drafts beside a usable conversation and survives reload", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})

    File.mkdir_p!(Project.path(target, "out"))
    File.write!(Project.path(target, "out/latch.stl"), "working mesh")

    manifest(target, "working", [
      %{
        "id" => "latch",
        "role" => "part",
        "url" => Project.url(target, Project.path(target, "out/latch.stl"))
      }
    ])

    tile = staged_tile(ctx.project, round.id, proposal)
    assert tile.id == "contender:" <> proposal.project_id
    assert tile.source == "draft:" <> draft["id"]
    assert tile.manifest["version"] == "working"

    assert Enum.any?(tile.manifest["objects"], fn row ->
             String.starts_with?(row["url"] || "", "/files/#{proposal.project_id}/") and
               String.contains?(row["url"], ".clay/drafts/")
           end)

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#multicam-state[data-round]")
    assert has_element?(view, "#comparison-details:not([open])")
    assert has_element?(view, "#composer-form")
    refute has_element?(view, "#chat-panel[hidden]")
    assert has_element?(view, "#multicam-end[data-label]")

    socket = :sys.get_state(view.pid).socket
    sub = socket.assigns.contender_subscriptions[proposal.project_id]
    feed_id = "draft:" <> draft["id"]

    page = %{
      project_id: proposal.project_id,
      turn_id: "draft-switch",
      from_seq: 1,
      through_seq: 1,
      snapshot: true,
      cues: [%{kind: :part_completed, feed_id: feed_id}],
      chapter_cues: []
    }

    send(view.pid, {:studio_cues, sub.ref, page})

    contender_id = proposal.project_id

    assert_push_event(
      view,
      "studio:cues",
      %{contender_id: ^contender_id, turn_id: "draft-switch", manifests: feeds},
      2_000
    )

    assert feeds["main"] == Compare.manifest(proposal.project)
    assert [%{"id" => "latch", "url" => url}] = feeds[feed_id]["objects"]
    assert String.starts_with?(url, "/files/#{proposal.project_id}/")
    assert tile.feeds["main"] == feeds["main"]
    assert tile.feeds[feed_id] == feeds[feed_id]

    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(reloaded, "#multicam-state[data-round]")
    assert has_element?(reloaded, "#comparison-board")
  end

  # On cube_and_sphere_pair the Main tile drew the ball green and each contender
  # tile drew it teal: the agent's draft wrote the ball with no colour, so Clay
  # gave it the part default, which a Take never lands over Main's colour.
  @tag spec: "agents.proposals_multicam.tile_source"
  test "a draft part whose colour Clay picked draws in its Main colour on the tile", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)

    manifest(proposal.project, "main", [
      %{"id" => "ball", "role" => "part", "color" => "#10b981"},
      %{"id" => "tag", "role" => "part", "color" => "#abcdef"},
      %{"id" => "base", "role" => "part"}
    ])

    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Ball 14 mm")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})

    manifest(target, "working", [
      %{"id" => "ball", "role" => "part", "color" => "#f59e0b"},
      %{"id" => "lid", "role" => "part", "color" => "#f59e0b"},
      %{"id" => "tag", "role" => "part", "color" => "#123456"},
      %{"id" => "base", "role" => "part", "color" => "#f59e0b"}
    ])

    feed = "draft:" <> draft["id"]
    colors = fn manifest -> Map.new(manifest["objects"], &{&1["id"], &1["color"]}) end
    tile = staged_tile(ctx.project, round.id, proposal)
    page = Compare.cue_manifests(proposal.project, [%{kind: :part_completed, feed_id: feed}])

    for drawn <- [tile.manifest, tile.feeds[feed], page[feed]] do
      # Main's colour for Main's part. The draft keeps its own for a new part,
      # a colour someone chose, and a part Main gives no colour.
      assert %{"ball" => "#10b981", "lid" => "#f59e0b", "tag" => "#123456", "base" => "#f59e0b"} =
               colors.(drawn)
    end
  end

  @tag spec: [
         "agents.proposals_multicam.shared_camera",
         "agents.proposals_multicam.leader",
         "agents.proposals_multicam.diff",
         "agents.proposals_multicam.blink",
         "agents.proposals_multicam.phone_admission"
       ]
  test "production Multicam layout policies keep cadence, hold and the four-view ceiling" do
    # The same check also runs headlessly against actual Stage geometry on both devices.
    check = File.read!("assets/viewer-test/multicam-check.js")

    assert {output, 0} =
             System.cmd(
               "node",
               ["--input-type=module", "--eval", "(#{check})(null).then(console.log)"],
               stderr_to_stdout: true
             )

    assert output =~ "PASS production layout"
  end

  @tag spec: "agents.eval_lineup.save_ui"
  test "a round saves its fork design and latest pick as an eval, with recoverable name errors",
       ctx do
    File.write!(Path.join(ctx.project.dir, "vial.scad"), "cube(10);")
    round = create_round(ctx.project)
    File.write!(Path.join(ctx.project.dir, "vial.scad"), "cube(99);")
    before = History.fingerprint(ctx.project)
    revisions = History.list(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?round=#{round.id}")
    assert has_element?(view, "#comparison-save-eval", "Save as eval")
    view |> element("#comparison-save-eval") |> render_click()
    assert has_element?(view, "#comparison-eval-name[value^='compare_']")
    refute has_element?(view, "#comparison-eval-saved")

    for name <- ["../escape", "Uppercase", ""] do
      view |> form("#comparison-eval-form", eval: %{name: name}) |> render_submit()
      assert has_element?(view, "#comparison-eval-error", "lowercase")
      assert has_element?(view, "#comparison-eval-name[value='#{name}']")
      refute has_element?(view, "#comparison-eval-saved")
    end

    picked = List.last(round.proposals)

    Repo.update!(
      Ecto.Changeset.change(round,
        picked_proposal_id: picked.id,
        picked_at: DateTime.utc_now(),
        pick_state: "picked"
      )
    )

    view |> form("#comparison-eval-form", eval: %{name: "vial_case"}) |> render_submit()
    assert has_element?(view, "#comparison-eval-saved[role=status]", "vial_case")
    refute has_element?(view, "#comparison-eval-form")
    root = Application.fetch_env!(:clay, :eval_scenarios_dir)
    json = Path.join(root, "vial_case.json")
    assert {:ok, scenario} = Clay.Eval.Scenario.load(json, root)
    assert scenario.turns == [round.request]
    assert scenario.metadata["round_id"] == round.id
    assert scenario.metadata["picked"]["backend"] == picked.backend
    assert File.read!(scenario.setup["files"]["vial.scad"]) == "cube(10);"
    assert History.fingerprint(ctx.project) == before
    assert History.list(ctx.project) == revisions
    assert File.read!(Path.join(ctx.project.dir, "vial.scad")) == "cube(99);"

    saved = File.read!(json)
    view |> element("#comparison-save-eval") |> render_click()
    view |> form("#comparison-eval-form", eval: %{name: "vial_case"}) |> render_submit()
    assert has_element?(view, "#comparison-eval-error", "already exists")
    assert has_element?(view, "#comparison-eval-name[value='vial_case']")
    refute has_element?(view, "#comparison-eval-saved")
    assert File.read!(json) == saved
    view |> element("#comparison-eval-cancel") |> render_click()
    refute has_element?(view, "#comparison-eval-form")
    view |> element("#comparison-close") |> render_click()
    # The eval form is closed. Fake a stale submit to prove refusal.
    render_hook(view, "compare_eval_save", %{"eval" => %{"name" => "closed_round"}})
    refute File.exists?(Path.join(root, "closed_round.json"))
  end

  @tag spec: "agents.eval_lineup.save_ui"
  test "saving an eval requires an open round belonging to this project and refuses hosted events",
       ctx do
    round = create_round(ctx.project)
    {:ok, other} = Projects.create("Another design")
    {:ok, other_view, _} = live(ctx.conn, ~p"/p/#{other.id}")
    render_hook(other_view, "compare_eval_open", %{"id" => round.id})
    render_hook(other_view, "compare_eval_save", %{"eval" => %{"name" => "foreign_round"}})
    refute has_element?(other_view, "#comparison-eval-form")

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?round=#{round.id}")
    view |> element("#comparison-save-eval") |> render_click()

    for forged <- [[], %{"name" => []}] do
      render_hook(view, "compare_eval_save", %{"eval" => forged})
      assert has_element?(view, "#comparison-eval-error", "lowercase")
    end

    Application.put_env(:clay, :hosted, true)
    view |> form("#comparison-eval-form", eval: %{name: "hosted_round"}) |> render_submit()
    # Hosted removed the open control. Fake a stale event to prove refusal.
    refute has_element?(view, "#comparison-save-eval")
    render_hook(view, "compare_eval_open", %{})

    hosted =
      render_component(&Compare.board/1,
        round: round,
        cards: [],
        eval_form: Phoenix.Component.to_form(%{"name" => "hosted_round"}, as: :eval)
      )
      |> LazyHTML.from_fragment()

    assert Enum.empty?(LazyHTML.query(hosted, "#comparison-save-eval, #comparison-eval-form"))
    refute File.exists?(Application.fetch_env!(:clay, :eval_scenarios_dir))
  end

  @tag spec: "agents.proposals.screens.start"
  test "the sheet keeps the request, changes the lineup and starts a real round", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#composer-compare")
    assert has_element?(view, "#menu-agent-settings")
    assert has_element?(view, "#menu-agent-codex")
    assert has_element?(view, "#composer-compare-mobile[aria-label=Compare]")
    render_hook(view, "compare_request", %{"text" => "A slim case for six vials"})
    assert has_element?(view, "#compare-sheet[data-show=true]")
    assert has_element?(view, "#compare-request", "A slim case for six vials")
    assert has_element?(view, "#compare-entry-0")
    assert has_element?(view, "#compare-entry-1")
    view |> element("#compare-add") |> render_click()
    assert has_element?(view, "#compare-entry-2")
    view |> element("#compare-remove-2") |> render_click()
    refute has_element?(view, "#compare-entry-2")

    view
    |> form("#compare-form", %{
      "request" => "A slim case for six vials",
      "lineup" => form_lineup()
    })
    |> render_submit()

    render_async(view, 30_000)

    assert has_element?(view, "#compare-sheet[data-show=false]")
    assert has_element?(view, "#comparison-board")
    [round] = Proposals.rounds(ctx.project)
    assert has_element?(view, "#area-proposal-#{hd(round.proposals).id}")
    assert has_element?(view, "#comparison-progress", "of 2")
  end

  @tag spec: "agents.proposals.screens.start"
  test "the sheet explains unavailable providers and requires two", ctx do
    [first, second | _] = Proposals.lineup_options(ctx.project)

    for backend <- ~w(claude codex antigravity) do
      available = if first.backend == backend, do: second, else: first

      unavailable = %{
        second
        | backend: backend,
          ready?: false,
          reason: "Sign in to use this agent"
      }

      html =
        render_component(&Compare.request_sheet/1,
          form: Phoenix.Component.to_form(%{"request" => "Cube"}),
          options: [available, unavailable],
          lineup: [available.default],
          images: [],
          upload: %{ref: "compare-upload", entries: []},
          project: ctx.project
        )

      page = LazyHTML.from_fragment(html)
      assert LazyHTML.query(page, "#compare-needs-providers") |> Enum.count() == 1

      assert LazyHTML.query(
               page,
               "#compare-unavailable-#{backend} a[target='_blank'][rel='noopener'][href='#{Compare.setup_url(backend)}']"
             )
             |> Enum.count() ==
               1

      assert LazyHTML.query(page, "#compare-ask[disabled]") |> Enum.count() == 1
    end
  end

  @tag spec: "agents.proposals.screens.start"
  test "an attached photo survives a failed start and goes to the next round", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    png =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1ZkAAAAASUVORK5CYII="
      )

    upload =
      file_input(view, "#composer-form", :attach, [
        %{name: "vial.png", content: png, type: "image/png"}
      ])

    render_upload(upload, "vial.png")
    render_hook(view, "compare_request", %{"text" => "A case for this vial"})
    assert has_element?(view, "#compare-upload-photos img")

    view
    |> form("#compare-form", %{"request" => " ", "lineup" => form_lineup()})
    |> render_submit()

    render_async(view, 30_000)

    assert has_element?(view, "#compare-error", "Describe")
    assert has_element?(view, "#compare-photos img")
    render_hook(view, "compare_close", %{})
    assert has_element?(view, "#composer-form .kc-attachments img")
    render_hook(view, "compare_request", %{"text" => "A case for this vial"})

    view
    |> form("#compare-form", %{"request" => "A case for this vial", "lineup" => form_lineup()})
    |> render_submit()

    render_async(view, 30_000)

    assert has_element?(view, "#comparison-board")
    [round] = Proposals.rounds(ctx.project)
    assert [image] = round.images
    assert File.regular?(Path.join(ctx.project.dir, image))
  end

  @tag spec: "agents.proposals.screens.start"
  test "Compare names CLI defaults and keeps Default effort through the submitted round", ctx do
    keys = ~w(CLAUDE_CONFIG_DIR CLAUDE_CODE_EFFORT_LEVEL ANTHROPIC_MODEL ANTHROPIC_DEFAULT_MODEL)
    previous = Map.new(keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)

    for key <- keys, do: System.delete_env(key)
    config = Path.join(ctx.root, "claude-config")
    %{id: model} = hd(Clay.Agent.Catalog.models("claude"))
    File.mkdir_p!(config)

    File.write!(
      Path.join(config, "settings.json"),
      Jason.encode!(%{
        "model" => "opus",
        "modelSettings" => %{model => %{"effortLevel" => "xhigh"}}
      })
    )

    System.put_env("CLAUDE_CONFIG_DIR", config)
    Projects.update(ctx.project, agent_settings: %{"claude" => %{"model" => model}})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_hook(view, "compare_request", %{"text" => "A small case"})

    params = %{
      "request" => "A small case",
      "lineup" =>
        Map.put(form_lineup(), "0", %{"backend" => "claude", "model" => model, "effort" => ""})
    }

    view |> form("#compare-form", params) |> render_change()
    assert has_element?(view, "#compare-model-0 option[value='']", "Default (Opus 5.5 · Medium)")
    assert has_element?(view, "#compare-effort-0 option[value=''][selected]", "Default (Medium)")
    view |> form("#compare-form", params) |> render_submit()
    render_async(view, 30_000)
    [round] = Proposals.rounds(ctx.project)
    claude = Enum.find(round.proposals, &(&1.backend == "claude"))
    assert claude.model == model
    assert claude.effort == "medium"
  end

  @tag spec: "agents.proposals_multicam.review"
  test "reload opens the board, chips flip the read-only viewer and a broadcast updates the card",
       ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready(proposal)
    File.write!(Project.path(ctx.project, "out/cube.stl"), "original mesh")
    parent_url = Project.url(ctx.project, Project.path(ctx.project, "out/cube.stl"))

    manifest(proposal.project, "proposal", [
      %{
        "id" => "cube",
        "role" => "part",
        "url" => parent_url,
        "marks" => %{"url" => parent_url},
        "paint" => %{"url" => parent_url}
      }
    ])

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-board")
    view |> element("#area-proposal-#{proposal.id}") |> render_click()

    assert_push_event(view, "viewer:scene", %{
      "version" => "proposal",
      "objects" => [%{"url" => url}]
    })

    assert String.starts_with?(url, "/files/#{proposal.project_id}/")
    assert get(ctx.conn, url).resp_body == "proposal mesh"
    [object] = Compare.manifest(proposal.project)["objects"]

    for nested <- [object["marks"]["url"], object["paint"]["url"]] do
      assert String.starts_with?(nested, "/files/#{proposal.project_id}/")
      assert get(ctx.conn, nested).resp_body == "proposal mesh"
    end

    assert has_element?(view, "#viewer[data-area='proposal-#{proposal.id}']")
    assert has_element?(view, "#multicam-state[data-paused=true]")
    assert has_element?(view, "#multicam-resume")
    # The read-only contender has no Delete control. Fake the event to prove refusal.
    render_hook(view, "delete", %{"id" => "cube"})
    assert length(Scene.load(proposal.project).objects) == 1
    view |> element("#area-main") |> render_click()
    refute has_element?(view, "#viewer[data-area]")

    Repo.update!(Ecto.Changeset.change(proposal, state: :failed, failure: "The agent signed out"))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#proposal-#{proposal.id}[data-state=failed]")
    assert has_element?(view, "#proposal-status-#{proposal.id}", "The agent signed out")
    view |> element("#comparison-close") |> render_click()
    assert has_element?(view, "#round-#{round.id}")
    assert has_element?(view, "#round-#{round.id}", "Could not finish")
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#comparison-board")
  end

  @tag spec: ["agents.proposals.screens.pick", "agents.proposals_multicam.whole_take"]
  test "Take previews actual parts, source dependencies, removals and remaining draft work",
       ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))
    File.mkdir_p!(Path.join(proposal.project.dir, "parts"))

    File.write!(
      Path.join(proposal.project.dir, "parts/latch.scad"),
      "include <../sizes.scad>\ncube(width);"
    )

    File.write!(Path.join(proposal.project.dir, "sizes.scad"), "width=12;")
    [part] = Scene.load(proposal.project).objects

    :ok =
      Scene.save(proposal.project, %Scene{
        objects: [%{part | source: %{"type" => "scad", "file" => "parts/latch.scad"}}]
      })

    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Lid study")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{objects: [%{part | id: "lid", name: "Lid"}]})

    # Persist a removed baseline object, as a completed round would record it.
    baseline = Map.put(round.baseline, "objects", %{"old_lid" => "old-hash"})
    round = Repo.update!(Ecto.Changeset.change(round, baseline: baseline))
    assert {:ok, preview} = Compare.take_preview(round, proposal)

    assert Enum.map(preview.parts, &{&1.id, &1.action}) == [
             {"cube", "Add"},
             {"old_lid", "Remove"}
           ]

    assert "parts/latch.scad" in preview.files
    assert "sizes.scad" in preview.files
    assert preview.drafts == ["Lid study"]

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    # Overwrite after mount to confirm 1-click Take reads current source bytes.
    File.write!(Path.join(proposal.project.dir, "sizes.scad"), "width=15;")
    view |> element("#proposal-pick-#{proposal.id}") |> render_click()
    refute has_element?(view, "#comparison-pick-form")
    picked = await_pick(ctx.project, round.id)
    assert picked.picked_proposal_id == proposal.id
    assert File.read!(Path.join(ctx.project.dir, "sizes.scad")) == "width=15;"
  end

  @tag spec: "agents.proposals.screens.pick"
  test "empty proposals cannot be picked, and finished parts take in one click",
       ctx do
    round = create_round(ctx.project)
    [proposal, other] = round.proposals
    Repo.update!(Ecto.Changeset.change(proposal, state: :done))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#proposal-pick-#{proposal.id}[disabled]")
    ready(proposal)
    Repo.update!(Ecto.Changeset.change(other, state: :running))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#proposal-checks-#{proposal.id}", "Pass 2")
    assert has_element?(view, "#proposal-checks-#{proposal.id}", "Warn 1")
    assert has_element?(view, "#proposal-checks-#{proposal.id}", "Fail 0")
    assert has_element?(view, "#proposal-pick-#{proposal.id}:not([disabled])")
    view |> element("#proposal-pick-#{proposal.id}") |> render_click()
    refute has_element?(view, "#comparison-pick-form")
    picked = await_pick(ctx.project, round.id)
    assert picked.picked_proposal_id == proposal.id
  end

  @tag spec: "agents.proposals.screens.pick"
  test "a refused pick flashes the collision and keeps Main's changed part", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready(proposal)

    changed =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [30, 30, 30]}
      })

    # Main changes before the click arrives, so take_preview catches the collision.
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    :ok = Scene.save(ctx.project, %Scene{objects: [changed]})
    view |> element("#proposal-pick-#{proposal.id}") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#flash-error",
             "Main changed cube since this comparison started."
           )

    refute_push_event(view, "multicam:taken", %{})
    assert has_element?(view, "#comparison-board")
    assert Scene.load(ctx.project).objects == [changed]
    refute has_element?(view, "#round-verdict-#{round.id}")
  end

  @tag spec: ["agents.proposals_multicam.tile_outcome", "agents.proposals.screens.pick"]
  test "a proposal page closes Pick on a part Main also changed and points to the board", ctx do
    round = create_round(ctx.project)
    [proposal, other] = round.proposals
    proposal = ready(proposal)
    # The other agent still works, so the proposal page follows the round.
    Repo.update!(Ecto.Changeset.change(other, state: :running))
    board = "/p/#{ctx.project.id}?round=#{round.id}"

    changed =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [30, 30, 30]}
      })

    # Main changes cube while the proposal page is open.
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}")
    :ok = Scene.save(ctx.project, %Scene{objects: [changed]})
    send(view.pid, {:proposal_round, ctx.project.id, round.id})
    assert has_element?(view, "#proposal-banner-pick[disabled]")
    assert has_element?(view, "#proposal-banner-collision", "Main changed cube since")

    assert has_element?(
             view,
             "#proposal-banner-collision a[href='#{board}']",
             "Open the comparison"
           )

    assert has_element?(view, "#proposal-banner-collision", Compare.by_part_on_board() <> ".")

    # A fresh page closes Pick and says why.
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}")
    assert has_element?(view, "#proposal-banner-pick[disabled]")
    assert has_element?(view, "#proposal-banner-collision", "Main changed cube since")

    assert has_element?(
             view,
             "#proposal-banner-collision a[href='#{board}']",
             "Open the comparison"
           )

    assert has_element?(view, "#proposal-banner-collision", Compare.by_part_on_board() <> ".")

    # A click from a page drawn before Main moved gets the same reason.
    render_click(view, "compare_origin_pick", %{})
    assert has_element?(view, "#flash-error", "Collides with Main:")

    assert has_element?(
             view,
             "#flash-error",
             "Main changed cube since this comparison started. " <>
               Compare.by_part_on_board() <> "."
           )

    refute has_element?(view, "#comparison-pick-form")

    # This page has no per-part Take, so nothing tells the person to choose it here.
    for selector <- ~w(#flash-error #proposal-banner #comparison-pick-sheet),
        do: refute(has_element?(view, selector, Outcome.by_part()))

    # A contender still at work is not in the board's per-part Take yet, so its
    # page sends no one there.
    ready(proposal, :running)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}")
    assert has_element?(view, "#proposal-banner-pick[disabled]")
    refute has_element?(view, "#proposal-banner-collision")

    # When it finishes, the board offers it, and the followed page names the collision.
    ready(proposal)
    send(view.pid, {:proposal_round, ctx.project.id, round.id})
    assert has_element?(view, "#proposal-banner-pick[disabled]")

    assert has_element?(
             view,
             "#proposal-banner-collision a[href='#{board}']",
             "Open the comparison"
           )

    # An ended contender with nothing to take names none.
    ready(proposal, :done, %{"changed" => false})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}")
    assert has_element?(view, "#proposal-banner-pick[disabled]")
    refute has_element?(view, "#proposal-banner-collision")
  end

  @tag spec: "agents.proposals.screens.tenant"
  test "a proposal page has a banner and files that only its owner can open", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready(proposal)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}")
    assert has_element?(view, "#proposal-banner", "Proposal from Compare test")
    assert has_element?(view, "#proposal-banner a[href='/p/#{ctx.project.id}']")
    refute has_element?(view, "#composer-compare")
    assert has_element?(view, "#agent-settings-sheet")
    assert has_element?(view, "#agent-choice[phx-click]")
    assert has_element?(view, "#agent-backend")
    original = Projects.get!(proposal.project_id)

    # Proposal follow-ups can switch harness, model and effort while keeping the
    # original comparison lineup row (`Proposal`) intact for scoring.
    alternate = if original.agent_backend == "claude", do: "codex", else: "claude"
    view |> element("#agent-backend-#{alternate}") |> render_click()
    switched = Projects.get!(proposal.project_id)
    assert switched.agent_backend == alternate

    saved_proposal = Clay.Repo.get!(Clay.Proposals.Proposal, proposal.id)
    assert saved_proposal.backend == proposal.backend
    assert saved_proposal.model == proposal.model
    assert saved_proposal.effort == proposal.effort

    render_hook(view, "compare_request", %{"text" => "Nested comparison"})
    refute has_element?(view, "#compare-form")
    assert has_element?(view, "#proposal-banner-pick:not([disabled])")
    refute has_element?(view, "[id^=area-proposal-]")

    stranger = Clay.AccountsFixtures.user_fixture()
    outsider = log_in_user(build_conn(), stranger)
    url = Project.url(proposal.project, Project.path(proposal.project, "out/cube.stl"))
    assert get(ctx.conn, url).status == 200
    assert get(outsider, url).status in [404, 403]
    assert {:error, {:redirect, %{to: "/"}}} = live(outsider, ~p"/p/#{proposal.project_id}")
    html = outsider |> get(~p"/comparisons") |> html_response(200)

    assert LazyHTML.from_fragment(html)
           |> LazyHTML.query("#comparisons-empty")
           |> LazyHTML.to_tree() != []

    {:ok, outsider_record, _} = live(outsider, ~p"/comparisons")
    assert has_element?(outsider_record, "#comparisons-empty")
    refute has_element?(outsider_record, "#comparison-recent-#{round.id}")
  end

  @tag spec: "agents.proposals_multicam.review"
  test "the standalone proposal refuses scene edits and exposes read-only Parts and Tune", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))
    before = Scene.load(proposal.project)
    parent_before = Scene.load(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}?tab=objects&sel=cube")

    assert has_element?(view, "#viewer[data-read-only=true]")
    assert has_element?(view, "#area-object-cube")
    refute has_element?(view, "#parts-tools")
    refute has_element?(view, "[phx-click=toggle_visible]")

    for {event, params} <- [
          {"toggle_visible", %{"id" => "cube"}},
          {"delete", %{"id" => "cube"}},
          {"duplicate", %{"id" => "cube"}},
          {"object_change", %{"object_id" => "cube", "name" => "Changed"}},
          {"viewer:moved", %{"id" => "cube", "matrix" => List.duplicate(0, 16)}},
          {"param", %{"_target" => ["size"], "size" => "99"}}
        ] do
      render_hook(view, event, params)
      assert Scene.load(proposal.project) == before
      assert Scene.load(ctx.project) == parent_before
    end

    view |> element("#tab-tune") |> render_click()
    assert has_element?(view, "#tune-read-only")
    refute has_element?(view, "[phx-change=param]")
    assert has_element?(view, "#proposal-banner-pick:not([disabled])")

    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}?tab=objects")
    assert has_element?(reloaded, "#viewer[data-read-only=true]")
    assert has_element?(reloaded, "#area-object-cube")
    assert Scene.load(proposal.project) == before
  end

  @tag :openscad
  @tag spec: "agents.proposals.screens.record"
  test "Comparisons shows an undone pick without a league win after reload", ctx do
    round = create_round(ctx.project)
    [proposal | _] = round.proposals
    ready(proposal)
    assert {:ok, picked} = Proposals.pick(ctx.project, round.id, proposal.id, switch_agent: false)
    {:ok, record, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(record, "#comparison-recent-#{round.id}", "Picked Claude")

    assert {:ok, _} = History.restore(ctx.project, picked.before_revision)
    File.write!(Path.join(ctx.project.dir, "my-edit.scad"), "cube(7);\n")
    assert {:ok, _} = History.checkpoint(ctx.project, "My later edit", "user")

    {:ok, reloaded, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(reloaded, "#comparison-recent-#{round.id}", "Pick undone")
    refute has_element?(reloaded, "#comparison-recent-#{round.id}", "Picked Claude")
    assert has_element?(reloaded, "#comparisons-models tr:first-child td:first-of-type", "0")
  end

  @tag spec: "agents.proposals.screens.record"
  test "Comparisons explains the empty record and lists measured rounds without inventing costs",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(view, "#comparisons-empty")
    assert has_element?(view, "#comparisons-start[href='/']")
    round = create_round(ctx.project)
    [proposal, other] = round.proposals
    ready(proposal)

    Repo.update!(
      Ecto.Changeset.change(other,
        state: :failed,
        backend: proposal.backend,
        metrics: %{"payer" => "api_key"}
      )
    )

    Repo.update!(
      Ecto.Changeset.change(round, picked_proposal_id: proposal.id, picked_at: DateTime.utc_now())
    )

    {:ok, filled, _} = live(ctx.conn, ~p"/comparisons")
    refute has_element?(filled, "#comparisons-empty")
    assert has_element?(filled, "#comparisons-league", "Too few rounds")
    assert has_element?(filled, "#comparisons-league", "$0.12")
    assert has_element?(filled, "#comparisons-league", "Not measured")
    assert has_element?(filled, "#comparison-recent-#{round.id}", "Picked Claude")

    assert has_element?(
             filled,
             "#comparison-recent-#{round.id}",
             "$0.12 recorded; other usage not measured"
           )

    refute has_element?(filled, "#comparison-recent-#{round.id}", "so far")
    {:ok, parent, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?round=#{round.id}")
    assert has_element?(parent, "#comparison-read-only")
    assert has_element?(parent, "#comparison-total-usage", "recorded; other usage not measured")

    Repo.update!(
      Ecto.Changeset.change(other,
        state: :running,
        backend: proposal.backend,
        metrics: %{"payer" => "api_key"}
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(parent)
    assert has_element?(parent, "#comparison-total-usage", "$0.12 recorded so far")

    Repo.update!(
      Ecto.Changeset.change(other,
        state: :failed,
        backend: proposal.backend,
        metrics: %{"payer" => "api_key"}
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(parent)
    refute has_element?(parent, "#comparison-total-usage", "so far")
    refute has_element?(parent, "#proposal-pick-#{proposal.id}")
    parent |> element("#comparison-close") |> render_click()
    assert_patch(parent, ~p"/p/#{ctx.project.id}")
    refute has_element?(parent, "#comparison-board")
    {:ok, picked, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?picked=#{round.id}")
    assert has_element?(picked, "#toast", "Picked Claude")
    refute has_element?(picked, "#comparison-board")
    {:ok, home, _} = live(ctx.conn, ~p"/")
    assert has_element?(home, "#projects-comparisons[href='/comparisons']")
  end

  @tag spec: ["agents.proposals.metrics", "agents.proposals.screens.usage"]
  test "a real plan result keeps its window and shows API equivalents on every Compare view",
       ctx do
    frames =
      File.read!("test/fixtures/agent/claude_runtime.jsonl")
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    fake_claude(ctx.root, ":", frames)
    round = create_round(ctx.project, dispatch: true)
    proposal = Enum.find(round.proposals, &(&1.backend == "claude"))
    measured = proposal.metrics
    assert measured["payer"] == "plan"
    assert measured["plan"]["window"] == "seven_day"
    assert measured["plan"]["used_percent"] == 47
    assert measured["tokens"] == 92_616
    assert measured["first_run"]["payer"] == "plan"
    assert measured["first_run"]["plan"] == measured["plan"]
    assert measured["pricing_basis"] == "Claude Code reported estimate"
    assert measured["first_run"]["pricing_basis"] == measured["pricing_basis"]
    assert measured["first_run"]["finished_at"] == measured["finished_at"]

    proposal =
      ready(
        proposal,
        :done,
        Map.take(measured, ~w(cost_usd tokens payer plan pricing_basis first_run finished_at))
      )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    {:ok, plan_record, _} = live(ctx.conn, ~p"/comparisons")

    for {page, id} <- [
          {view, "proposal-usage-#{proposal.id}"},
          {view, "comparison-total-usage-0"},
          {plan_record, "comparison-model-usage-0-0"},
          {plan_record, "comparison-recent-usage-#{round.id}-0"}
        ] do
      assert has_element?(page, "##{id}-primary", "92.6K tokens")
      refute has_element?(page, "##{id}-primary", "$")
      assert has_element?(page, "##{id}-plan", "7-day window 47% used")
      assert has_element?(page, "##{id}-equivalent", "API equivalent $0.01")
      refute has_element?(page, "##{id}-equivalent", "$0.006377")

      assert has_element?(
               page,
               "##{id}-estimate:not([open]) summary",
               "API-equivalent estimate, not billed"
             )

      assert has_element?(page, "##{id}-estimate p", "$0.006377")
      assert has_element?(page, "##{id}-estimate p", "Claude Code reported estimate")
    end

    GenServer.stop(plan_record.pid)

    # A follow-up's payer and tokens must not change the first-run record.
    Repo.update!(
      Ecto.Changeset.change(proposal,
        metrics:
          Map.merge(measured, %{
            "payer" => "api_key",
            "tokens" => 5,
            "cost_usd" => 9.99,
            "plan" => nil
          })
      )
    )

    {:ok, record, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(record, "#comparisons-models p[id$='-primary']", "92.6K tokens")
    assert has_element?(record, "#comparisons-models [id$='-plan']", "7-day window 47% used")
    assert has_element?(record, "#comparisons-models [id$='-equivalent']", "API equivalent $0.01")

    assert has_element?(
             record,
             "#comparisons-models details:not([open]) summary",
             "API-equivalent estimate, not billed"
           )

    assert has_element?(record, "#comparison-recent-#{round.id} p[id$='-primary']", "$9.99")
    refute has_element?(record, "#comparison-recent-#{round.id}", "so far")
    refute has_element?(record, "#comparison-open-#{round.id} details")
  end

  @tag spec: "agents.proposals.screens.usage"
  test "billed payers lead with dollars while missing payer and missing plan windows stay honest",
       ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    for {payer, primary, plan, estimate} <- [
          {"api_key", "$0.12", nil, nil},
          {"clay", "$0.12", nil, nil},
          {"extra_usage", "Claude extra usage: $0.12", nil, nil},
          {"plan", "120 tokens", "On your Claude plan.", "API-equivalent estimate, not billed"},
          {nil, "120 tokens", nil, "API-equivalent estimate"}
        ] do
      metrics =
        proposal.metrics
        |> Map.put("payer", payer)
        |> Map.put("first_run", Map.put(proposal.metrics["first_run"], "payer", payer))

      Repo.update!(Ecto.Changeset.change(proposal, backend: "claude", metrics: metrics))
      Chat.broadcast(ctx.project.id, {:round, round.id})
      render(view)
      {:ok, record, _} = live(ctx.conn, ~p"/comparisons")

      for {page, id} <- [
            {view, "proposal-usage-#{proposal.id}"},
            {record, "comparison-model-usage-0-0"},
            {record, "comparison-recent-usage-#{round.id}-0"}
          ] do
        assert has_element?(page, "##{id}-primary", primary)

        if plan,
          do: assert(has_element?(page, "##{id}-plan", plan)),
          else: refute(has_element?(page, "##{id}-plan"))

        if estimate do
          assert has_element?(page, "##{id}-equivalent", "API equivalent $0.12")
          assert has_element?(page, "##{id}-estimate:not([open]) summary", estimate)

          if is_nil(payer),
            do: refute(has_element?(page, "##{id}-estimate summary", "not billed"))
        else
          refute has_element?(page, "##{id}-estimate")
          refute has_element?(page, "##{id}-equivalent")
        end
      end

      render_hook(view, "compare_pick_close", %{})
      GenServer.stop(record.pid)
    end

    Repo.update!(
      Ecto.Changeset.change(proposal,
        backend: "antigravity",
        metrics: Map.merge(proposal.metrics, %{"payer" => nil, "cost_usd" => nil})
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#proposal-usage-#{proposal.id}-primary", "120 tokens")
    refute has_element?(view, "#proposal-usage-#{proposal.id}-equivalent")
    refute has_element?(view, "#proposal-usage-#{proposal.id}-estimate")
  end

  @tag spec: "agents.proposals.screens.usage"
  test "model medians separate payers and keep the latest plan window rather than averaging it",
       ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)

    plan = %{
      "source" => "claude",
      "label" => "Claude plan",
      "window" => "seven_day",
      "used_percent" => 47,
      "resets_at" => nil
    }

    for {proposal, tokens, cost, used, finished, source} <- [
          {first, 100, 0.2, 47, "2026-11-06T01:00:00Z", "Claude Code reported estimate"},
          {second, 300, 0.6, 75, "2026-11-06T02:00:00Z", "Reference model rates"}
        ] do
      measured =
        Map.merge(proposal.metrics, %{
          "tokens" => tokens,
          "cost_usd" => cost,
          "payer" => "plan",
          "pricing_basis" => source,
          "plan" => Map.put(plan, "used_percent", used),
          "finished_at" => finished
        })

      measured = Map.put(measured, "first_run", Map.put(measured, "state", "done"))

      Repo.update!(
        Ecto.Changeset.change(proposal,
          backend: "claude",
          model: first.model,
          effort: first.effort,
          metrics: measured
        )
      )
    end

    {:ok, board, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    # The line sums two Claude agents and says so, rather than read as one.
    assert has_element?(board, "#comparison-total-usage-0-name", "Claude · 2 agents")
    # A line for one agent names the provider alone.
    alone =
      render_component(&Compare.round_usage/1,
        id: "alone",
        round: %{round | proposals: [Repo.reload!(first)]}
      )
      |> LazyHTML.from_fragment()

    assert alone |> LazyHTML.query("#alone-0-name") |> LazyHTML.text() == "Claude"
    assert has_element?(board, "#comparison-total-usage-0-primary", "400 tokens")
    assert has_element?(board, "#comparison-total-usage-0-plan", "75% used")
    {:ok, median, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(median, "#comparison-model-usage-0-0-primary", "200 tokens")
    assert has_element?(median, "#comparison-model-usage-0-0-plan", "75% used")
    assert has_element?(median, "#comparison-model-usage-0-0-equivalent", "API equivalent $0.40")
    assert has_element?(median, "#comparison-model-usage-0-0-estimate p", "$0.400000")

    for source <- ["Claude Code reported estimate", "Reference model rates"] do
      assert has_element?(median, "#comparison-model-usage-0-0-estimate p", source)
    end

    GenServer.stop(median.pid)

    second = Repo.reload!(second)
    partial = Map.put(second.metrics, "cost_usd", nil)
    Repo.update!(Ecto.Changeset.change(second, metrics: partial))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(board)

    assert has_element?(
             board,
             "#comparison-total-usage-0-equivalent",
             "API equivalent $0.20 recorded; other usage not measured"
           )

    refute has_element?(board, "#comparison-total-usage-0-equivalent", "so far")
    Repo.update!(Ecto.Changeset.change(second, state: :running, metrics: partial))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(board)

    assert has_element?(
             board,
             "#comparison-total-usage-0-equivalent",
             "API equivalent $0.20 recorded so far"
           )

    Repo.update!(Ecto.Changeset.change(second, state: :done, metrics: second.metrics))

    metrics =
      second.metrics
      |> put_in(["first_run", "payer"], "api_key")
      |> put_in(["first_run", "plan"], nil)

    Repo.update!(Ecto.Changeset.change(second, metrics: metrics))
    {:ok, mixed, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(mixed, "#comparisons-models p[id$='-primary']", "100 tokens")
    assert has_element?(mixed, "#comparisons-models p[id$='-primary']", "$0.60")
    assert has_element?(mixed, "#comparisons-models [id$='-plan']", "47% used")
    assert has_element?(mixed, "#comparisons-models details:not([open]) summary", "not billed")
    GenServer.stop(mixed.pid)

    Repo.update!(
      Ecto.Changeset.change(second, metrics: put_in(metrics, ["first_run", "state"], "failed"))
    )

    {:ok, completed_only, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(completed_only, "#comparison-model-usage-0-0-primary", "100 tokens")
    refute has_element?(completed_only, "#comparisons-models p[id$='-primary']", "$0.60")
  end

  @tag spec: "agents.proposals_multicam.review"
  test "the board and record share compact measurements without inventing missing usage", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))

    proposal =
      Repo.update!(
        Ecto.Changeset.change(proposal,
          metrics:
            Map.merge(proposal.metrics, %{
              "cost_usd" => nil,
              "tokens" => 2_071_491,
              "tool_calls" => 1234,
              "minutes" => 1234.5
            })
        )
      )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#proposal-usage-#{proposal.id}", "2.1M tokens")
    assert has_element?(view, "#proposal-tools-#{proposal.id}", "1.2K")
    assert has_element?(view, "#proposal-metrics-#{proposal.id}", "1.2K min")

    for {tokens, words} <- [{nil, "Not measured"}, {0, "0 tokens"}] do
      Repo.update!(
        Ecto.Changeset.change(proposal,
          metrics: Map.put(proposal.metrics, "tokens", tokens)
        )
      )

      Chat.broadcast(ctx.project.id, {:round, round.id})
      render(view)
      assert has_element?(view, "#proposal-usage-#{proposal.id}", words)
    end

    Repo.update!(
      Ecto.Changeset.change(proposal,
        metrics:
          proposal.metrics
          |> Map.put("cost_usd", 1234.5)
          |> put_in(["first_run", "cost_usd"], 1234.5)
          |> put_in(["first_run", "minutes"], 1234.5)
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#proposal-usage-#{proposal.id}", "$1.2K")
    {:ok, record, _} = live(ctx.conn, ~p"/comparisons")
    assert has_element?(record, "#comparisons-league", "$1.2K")
    assert has_element?(record, "#comparisons-league", "1.2K min")
  end

  @tag spec: "agents.proposals_multicam.review"
  test "a failed round keeps its reasons and the latest pad picture", ctx do
    round = create_round(ctx.project)

    for p <- round.proposals do
      Repo.update!(Ecto.Changeset.change(p, state: :failed, failure: "Sign in and try again"))
    end

    proposal = hd(round.proposals)
    picture = Project.path(proposal.project, "picture.png")
    File.write!(picture, <<137, 80, 78, 71>>)
    Chat.append(proposal.project, :pad_item, source: "show", pictures: [".clay/picture.png"])
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-failed", "Your design is unchanged")

    assert has_element?(
             view,
             "#proposal-#{proposal.id} img[src*='/files/#{proposal.project_id}/']"
           )

    assert has_element?(view, "#proposal-status-#{proposal.id}", "Sign in and try again")
    assert has_element?(view, "#proposal-pick-#{proposal.id}[disabled]")
  end

  @tag spec: ["agents.proposals_multicam.review", "agents.proposals.screens.pick"]
  test "a failed turn's finished result can be picked without false failure or retry advice",
       ctx do
    round = create_round(ctx.project)
    [proposal, other] = round.proposals
    ready(proposal, :failed)
    Repo.update!(Ecto.Changeset.change(other, state: :failed))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-progress", "1 of 2 can be picked")
    assert has_element?(view, "#proposal-status-#{proposal.id}", "Could not finish")
    refute has_element?(view, "#comparison-failed")
    view |> element("#proposal-pick-#{proposal.id}") |> render_click()
    picked = await_pick(ctx.project, round.id)
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert length(Scene.load(ctx.project).objects) == 1
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#comparison-read-only")
    refute has_element?(view, "#comparison-failed")
    :ok = Scene.save(proposal.project, %Scene{})
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#comparison-failed")
    assert length(Scene.load(ctx.project).objects) == 1

    message = "You changed cube after picking. Keep your edit or start a new comparison."
    Repo.update!(Ecto.Changeset.change(picked, pick_state: "failed", pick_error: message))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    view |> element("#comparison-close") |> render_click()
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#comparison-pick-failed", message)
    refute has_element?(view, "#comparison-pick-failed", "Choose a proposal below to try again")
    refute has_element?(view, "[id^=proposal-pick-]")
  end

  @tag spec: ["agents.proposals.screens.durable_pick", "agents.proposals_multicam.whole_take"]
  @tag timeout: 180_000
  test "an idle proposal replaces another tab's verdict on 1-click Pick", ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)
    [part] = Scene.load(second.project).objects

    :ok =
      Scene.save(second.project, %Scene{
        objects: [%{part | source: Map.put(part.source, "size", [22, 20, 20])}]
      })

    {:ok, idle, _} = live(ctx.conn, ~p"/p/#{second.project_id}")
    assert {:ok, _picked} = Proposals.pick(ctx.project, round.id, first.id, switch_agent: false)

    idle |> element("#proposal-banner-pick") |> render_click()
    assert await_pick(ctx.project, round.id).picked_proposal_id == second.id
    assert_redirect(idle, ~p"/p/#{ctx.project.id}?picked=#{round.id}")
  end

  @tag spec: ["agents.proposals_multicam.review", "agents.proposals.screens.durable_pick"]
  test "a swept comparison omits dead chips and re-picking but keeps measured part counts", ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)
    [part] = Scene.load(second.project).objects

    :ok =
      Scene.save(second.project, %Scene{
        objects: for(id <- ~w(cube lid spacer), do: %{part | id: id})
      })

    Repo.update!(Ecto.Changeset.change(second, metrics: Map.put(second.metrics, "parts", 3)))
    assert {:ok, _} = Proposals.pick(ctx.project, round.id, first.id, switch_agent: false)
    assert :ok = Proposals.sweep(now: DateTime.add(DateTime.utc_now(), 8, :day))
    assert {:error, :not_found} = Projects.get(second.project_id)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?round=#{round.id}")
    refute has_element?(view, "#area-proposal-#{second.id}")
    assert has_element?(view, "#area-proposal-#{first.id}")
    assert has_element?(view, "#proposal-metrics-#{second.id} dd:last-child", "3")
    refute has_element?(view, "#round-repick-#{round.id}")
    refute has_element?(view, "#comparison-repick")
    assert has_element?(view, "#comparison-progress", "Saved comparison")
    refute has_element?(view, "#comparison-progress", "can be picked")
    # No repick control exists for the swept round. Fake the stale click.
    render_hook(view, "compare_repick", %{"id" => round.id})
    refute has_element?(view, "#comparison-choosing-again")

    swept = Proposals.round(ctx.project, round.id)
    Repo.update!(Ecto.Changeset.change(swept, swept_at: nil))
    # The page still has no repick control after this storage-only update. Fake the stale click.
    render_hook(view, "compare_repick", %{"id" => round.id})
    assert has_element?(view, "#proposal-pick-#{second.id}[disabled]")
    assert has_element?(view, "#comparison-progress", "1 of 2 can be picked")
  end

  @tag spec: "agents.proposals.screens.pick"
  test "a verdict recorded in another tab closes the board and keeps a read-only verdict", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready(proposal)
    {:ok, first, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    {:ok, second, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    first |> element("#area-proposal-#{proposal.id}") |> render_click()

    Repo.update!(
      Ecto.Changeset.change(round, picked_proposal_id: proposal.id, picked_at: DateTime.utc_now())
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})

    for view <- [first, second] do
      render(view)
      refute has_element?(view, "#comparison-board")
      refute has_element?(view, "#viewer[data-area]")
      assert has_element?(view, "#round-verdict-#{round.id}", "You picked Claude")
      view |> element("#round-open-#{round.id}") |> render_click()
      assert has_element?(view, "#comparison-read-only")
      refute has_element?(view, "#proposal-pick-#{proposal.id}")

      # The stage tile's Take closes with the card's. The pick says it was
      # picked, and every other tile says why it is closed.
      payload = multicam_payload(view)

      assert %{"label" => "Picked", "take" => false, "reason" => "You picked this one"} =
               tile(payload, proposal).outcome

      assert %{"take" => false, "reason" => "Already picked" <> _} =
               tile(payload, List.last(round.proposals)).outcome

      # No tile leads once a pick stands, so Leading never marks one left behind.
      assert Enum.all?(payload["contenders"], &is_nil(&1["score"]))
    end

    Projects.update(ctx.project, agent_backend: "codex")
    Chat.broadcast(ctx.project.id, {:round, round.id})

    for view <- [first, second] do
      render(view)
      assert has_element?(view, "#menu-agent-codex[aria-checked=true]")
    end
  end

  @tag spec: "agents.proposals_multicam.review"
  test "a fake CLI's real turn ends on its proposal page", ctx do
    round = create_round(ctx.project)
    proposal = Enum.find(round.proposals, &(&1.backend == "claude"))
    Chat.subscribe(proposal.project_id)
    start_supervised!({Clay.Agent, proposal.project_id})
    assert :ok = Clay.Agent.send_message(proposal.project_id, "Describe a 20 mm cube")
    assert_receive {:agent, :idle}, 10_000
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{proposal.project_id}")
    assert has_element?(view, "#chat-entries", "A small cube.")
    assert has_element?(view, "#proposal-banner")
  end

  @tag spec: "agents.proposals.screens.start"
  test "the sheet explains and disables starting while the project's turn runs", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_hook(view, "compare_request", %{"text" => "A small case"})
    refute has_element?(view, "#compare-turn-running")
    refute has_element?(view, "#compare-ask[disabled]")

    send(view.pid, {:agent, :running})
    assert has_element?(view, "#compare-turn-running", "is still working on this project")
    assert has_element?(view, "#compare-ask[disabled]")

    send(view.pid, {:agent, :idle})
    refute has_element?(view, "#compare-turn-running")
    refute has_element?(view, "#compare-ask[disabled]")
  end

  @tag spec: "agents.proposals.screens.start"
  test "Starting keeps the page responsive and refuses another tap while Main renders", ctx do
    holder = hold_main(ctx.project, :render)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_hook(view, "compare_request", %{"text" => "A small case"})
    params = %{"request" => "A small case", "lineup" => form_lineup()}
    view |> form("#compare-form", params) |> render_submit()
    assert has_element?(view, "#compare-ask[disabled]", "Starting")
    assert has_element?(view, "#compare-request", "A small case")
    # Starting disables the submit button. Fake a repeated submit to prove refusal.
    render_hook(view, "compare_start", params)
    assert Proposals.rounds(ctx.project) == []
    send(holder, :release)
    render_async(view, 30_000)
    assert has_element?(view, "#comparison-board")
    assert length(Proposals.rounds(ctx.project)) == 1
  end

  @tag spec: "agents.proposals.screens.start"
  test "closing Starting exposes a later failure and Compare can open again", ctx do
    holder = hold_main(ctx.project, :render)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_hook(view, "compare_request", %{"text" => "A small case"})
    params = %{"request" => "A small case", "lineup" => form_lineup()}
    view |> form("#compare-form", params) |> render_submit()
    assert has_element?(view, "#compare-ask[disabled]", "Starting")
    render_hook(view, "compare_close", %{})
    assert has_element?(view, "#compare-sheet[data-show=false]")
    refute has_element?(view, "#compare-form")

    File.write!(Scene.path(ctx.project), "{")
    send(holder, :release)
    render_async(view, 30_000)
    assert has_element?(view, "#flash-error")
    assert Proposals.rounds(ctx.project) == []
    :ok = Scene.save(ctx.project, %Scene{})

    render_hook(view, "compare_request", %{"text" => "A small case"})
    assert has_element?(view, "#compare-sheet[data-show=true]")
    assert has_element?(view, "#compare-ask:not([disabled])")
    view |> form("#compare-form", params) |> render_submit()
    render_async(view, 30_000)
    assert has_element?(view, "#comparison-board")
  end

  @tag spec: ["agents.proposals.screens.durable_pick", "agents.proposals_multicam.whole_take"]
  test "a busy Pick can close, report failure and reopen on the parent and proposal pages", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))

    for location <- [:parent, :proposal] do
      File.write!(Path.join(proposal.project.dir, "broken.scad"), "cube([")
      [part] = Scene.load(proposal.project).objects

      :ok =
        Scene.save(proposal.project, %Scene{
          objects: [%{part | source: %{"type" => "scad", "file" => "broken.scad"}}]
        })

      holder = hold_main(ctx.project, :history)
      project = if location == :parent, do: ctx.project, else: proposal.project
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{project.id}")

      button =
        if location == :parent, do: "#proposal-pick-#{proposal.id}", else: "#proposal-banner-pick"

      view |> element(button) |> render_click()
      assert has_element?(view, "#comparison-pick-working")

      if location == :proposal do
        refute has_element?(view, "[id^=area-proposal-]")
        assert :sys.get_state(view.pid).socket.assigns.comparison_parent_subscription == round.id
        {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{project.id}")
        refute has_element?(reloaded, "[id^=area-proposal-]")
        GenServer.stop(reloaded.pid)
      end

      send(holder, :release)
      failed = await_pick(ctx.project, round.id, "failed")
      assert failed.pick_error =~ "doesn't render"
      error = failed.pick_error |> String.split("\n") |> hd()

      Chat.broadcast(ctx.project.id, {:round, round.id})
      send(view.pid, :comparison_tick)
      render(view)

      if location == :parent do
        assert has_element?(view, "#comparison-pick-failed", error)
      else
        assert has_element?(view, "#flash-error", error)
        refute has_element?(view, "[id^=area-proposal-]")
        assert :sys.get_state(view.pid).socket.assigns.comparison_parent_subscription == nil
      end

      assert has_element?(view, "#{button}:not([disabled])")
      GenServer.stop(view.pid)

      ready(proposal)
    end
  end

  @tag spec: "agents.proposals_multicam.review"
  test "finished cards name draft-only and unchanged outcomes and count only pickable results",
       ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    # In owner mode a stopped contender with uncopied drafts is directly pickable.
    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(first),
        state: :stopped,
        metrics:
          Map.merge(first.metrics, %{
            "changed" => [],
            "uncopied" => ["Latch study", "Lid study"],
            "parts" => 1
          })
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#comparison-progress", "2 of 2 can be picked")
    assert has_element?(view, "#proposal-pick-#{first.id}:not([disabled])")

    # Under hosted mode draft-only outcomes stay warn/unpickable alongside the other non-pickable outcomes.
    Application.put_env(:clay, :hosted, true)

    for {state, changed, drafts, parts, message} <- [
          {:done, false, [], 1, "No change to your design"},
          {:stopped, [], ["Latch study", "Lid study"], 1,
           "Only in a draft: Latch study, Lid study"},
          {:done, nil, [], 1, "Changes in Main not confirmed yet"},
          {:done, ["cube"], [], 0, "No finished parts in this proposal's Main yet"}
        ] do
      if parts == 0, do: Scene.save(first.project, %Scene{})

      metrics =
        Map.merge(first.metrics, %{"changed" => changed, "uncopied" => drafts, "parts" => parts})

      Repo.update!(Ecto.Changeset.change(Repo.reload!(first), state: state, metrics: metrics))
      Chat.broadcast(ctx.project.id, {:round, round.id})
      render(view)
      assert has_element?(view, "#proposal-status-#{first.id} [data-tone=warn]", message)
      refute has_element?(view, "#proposal-status-#{first.id}", "Ready")
      assert has_element?(view, "#round-agent-#{first.id}[data-tone=warn]", message)
      assert has_element?(view, "#comparison-progress", "1 of 2 can be picked")
      assert has_element?(view, "#proposal-pick-#{first.id}[disabled]")
      assert has_element?(view, "#proposal-pick-#{second.id}:not([disabled])")
    end

    Application.put_env(:clay, :hosted, false)
    ready(first)
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#comparison-progress", "2 of 2 can be picked")
    assert has_element?(view, "#proposal-status-#{first.id} [data-tone=pass]", "Ready")
  end

  # Replays the 2026-11-16 round: a start during the parent's turn, a contender
  # that only asked a question, one that ran out of time with work, and Main
  # moving under the round.
  @tag spec: [
         "agents.proposals_multicam.tile_outcome",
         "agents.proposals.limits",
         "agents.proposals.agent_view"
       ]
  test "the incident round: refused mid-turn, then honest tiles, cards and tool text", ctx do
    turn = running_turn(ctx.project)
    assert {:error, refusal} = Proposals.start(ctx.project, "A slim case", lineup())
    assert refusal == Proposals.turn_running_message(ctx.project)
    assert Proposals.rounds(ctx.project) == []
    assert comparisons(ctx.project) == "This project has no comparisons."
    # The stub drops its own registration: the Registry forgets a dead owner
    # only once its partition handles the exit.
    send(turn, {:release, self()})
    assert_receive :released
    stop_supervised!(Task)

    round = create_round(ctx.project)
    [first, second] = round.proposals
    asked = ready(first, :done, %{"changed" => [], "has_question" => true})
    late = ready(second, :failed, %{})
    failure = "The agent turn ran out of time after 1 h."
    late = Repo.update!(Ecto.Changeset.change(late, failure: failure))

    Chat.append(first.project, :question,
      text: "The draft copy stalled. How should I proceed?",
      options: ["Retry the copy", "Stop here"]
    )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    payload = multicam_payload(view)
    assert payload["main_label"] == "Main · reference"

    assert %{"label" => "Needs your answer", "take" => false, "reason" => reason} =
             tile(payload, asked).outcome

    assert reason == "It asked a question. No change to your design."

    assert %{"label" => "Ran out of time", "take" => true, "reason" => "1 part is ready to take"} =
             tile(payload, late).outcome

    assert has_element?(view, "#proposal-pick-#{asked.id}[disabled]")
    assert has_element?(view, "#proposal-outcome-#{late.id}", "1 part is ready to take")
    assert has_element?(view, "#comparison-progress", "1 of 2 can be picked")

    # The parent's agent reads the same outcomes.
    told = comparisons(ctx.project)
    assert told =~ "Main is unchanged since this comparison started."

    assert told =~
             "Take: closed. Needs your answer: It asked a question. No change to your design"

    assert told =~ ~s(Asked the person: "The draft copy stalled. How should I proceed?")
    assert told =~ "Take: open. Ran out of time: 1 part is ready to take"

    # The tile's Take has its own button, outside the Talk panel's card.
    assert has_element?(view, "#multicam-take-#{late.id}")

    view |> element("#multicam-take-#{asked.id}") |> render_click()

    assert has_element?(
             view,
             "#flash-error",
             "Needs your answer: It asked a question. No change to your design"
           )

    moved =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "name" => "Small cube",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [30, 30, 30]}
      })

    :ok = Scene.save(ctx.project, %Scene{objects: [moved]})
    Chat.broadcast(ctx.project.id, {:project, :changed})
    payload = multicam_payload(view)
    assert payload["main_label"] == "Main now, changed since this comparison started"

    assert %{"label" => "Collides with Main", "take" => false, "reason" => reason} =
             tile(payload, late).outcome

    # Main's own name for the part, as the person sees it there.
    assert reason =~ "Main changed Small cube since this comparison started"
    assert has_element?(view, "#proposal-status-#{late.id}", "Collides with Main")
    assert has_element?(view, "#proposal-outcome-#{late.id}", "Main changed Small cube since")
    assert has_element?(view, "#proposal-pick-#{late.id}[disabled]")
    assert has_element?(view, "#comparison-progress", "0 of 2 can be picked")

    told = comparisons(ctx.project)
    assert told =~ "Main changed since this comparison started: cube."

    assert told =~
             "Take: closed. Collides with Main: Main changed cube since this comparison started"

    round = Proposals.round(ctx.project, round.id)
    proposal = Enum.find(round.proposals, &(&1.id == late.id))

    assert {:ok, %{collision: "Main changed Small cube since this comparison started"}} =
             Compare.take_preview(round, proposal, ctx.project)

    view |> element("#multicam-take-#{late.id}") |> render_click()
    refute has_element?(view, "#comparison-take-preview")

    # The card answers the contender's question in its own thread.
    view
    |> element("#proposal-question-#{asked.id} .kc-option", "Stop here")
    |> render_click()

    assert_receive {:chat, %{"kind" => "user", "text" => "Stop here"}}, 2_000
    render_async(view)
    refute has_element?(view, "#proposal-question-#{asked.id}")
    refute tile(multicam_payload(view), asked).outcome["label"] == "Needs your answer"
  end

  # Stands in for the project's agent in the middle of a turn.
  defp running_turn(project) do
    test = self()

    turn =
      start_supervised!(
        {Task,
         fn ->
           {:ok, _} = Registry.register(Clay.AgentRegistry, project.id, nil)
           send(test, :turn_running)
           answer_running(project.id)
         end}
      )

    assert_receive :turn_running
    turn
  end

  defp answer_running(project_id) do
    receive do
      {:"$gen_call", from, :status} ->
        GenServer.reply(from, :running)

      {:release, from} ->
        :ok = Registry.unregister(Clay.AgentRegistry, project_id)
        send(from, :released)
    end

    answer_running(project_id)
  end

  # Round f5566767's Codex contender finished before has_question meant an
  # unanswered question. The tile, the card and the tool read the chat instead.
  @tag spec: ["agents.proposals_multicam.tile_outcome", "agents.proposals.agent_view"]
  test "a question answered after its turn recorded it no longer needs an answer", ctx do
    round = create_round(ctx.project)
    [answered, open] = round.proposals
    answered = ready(answered, :done, %{"changed" => [], "has_question" => true})
    open = ready(open, :done, %{"changed" => [], "has_question" => false})

    Chat.append(answered.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    Chat.append(answered.project, :user, text: "Hinged")
    Chat.append(open.project, :question, text: "Which hinge?", options: ["Pin", "Living"])

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    payload = multicam_payload(view)

    assert %{"label" => "Nothing to take", "reason" => "No change to your design"} =
             tile(payload, answered).outcome

    assert %{"label" => "Needs your answer", "take" => false} = tile(payload, open).outcome
    refute has_element?(view, "#proposal-question-#{answered.id}")
    assert has_element?(view, "#proposal-question-#{open.id}")

    told = comparisons(ctx.project)
    refute told =~ "Which lid?"
    assert told =~ "Take: closed. Nothing to take: No change to your design"

    assert told =~
             "Take: closed. Needs your answer: It asked a question. No change to your design"
  end

  defp comparisons(project) do
    actor = %Clay.MCP.LocalActor{project_id: project.id, tenant_id: project.tenant_id}
    result = Clay.MCP.Tools.call("list_comparisons", %{}, project.id, actor)
    refute result.isError
    Enum.map_join(result.content, "\n", & &1.text)
  end

  @tag spec: ["agents.proposals_multicam.tile_outcome", "agents.proposals.screens.review"]
  test "a card answer the agent declines keeps its question, and a running proposal or a picked round refuses",
       ctx do
    round = create_round(ctx.project)
    asked = ready(hd(round.proposals), :done, %{"changed" => [], "has_question" => true})
    Chat.append(asked.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    hinged = element(view, "#proposal-question-#{asked.id} .kc-option", "Hinged")
    sent? = fn -> Enum.any?(Chat.history(asked.project, 20), &(&1["text"] == "Hinged")) end

    error? = fn text ->
      shown? = has_element?(view, "#flash-error", text)
      render_hook(view, "lv:clear-flash", %{"key" => "error"})
      shown?
    end

    # The contender's own pause, which this page cannot lift. The options come
    # back drawn anew, and the main chat's question card is left alone.
    Projects.update(asked.project, allowance_pause: %{"reason" => "cost"})
    render_click(hinged)
    render_async(view)
    assert error?.("That proposal is paused. Open it to continue.")
    assert has_element?(view, "#proposal-question-#{asked.id} .kc-option", "Hinged")
    refute_push_event(view, "chat:question", %{})
    refute sent?.()
    Projects.update(Projects.get!(asked.project_id), allowance_pause: nil)

    # A turn this page has not heard of yet: the card still offers the answers.
    Repo.update!(Ecto.Changeset.change(Repo.reload!(asked), state: :running))
    render_click(hinged)
    assert error?.("That question is no longer open")
    refute sent?.()
    Repo.update!(Ecto.Changeset.change(Repo.reload!(asked), state: :done))

    # A pick this page has not heard of yet. The flash says why.
    Repo.get!(Proposals.Round, round.id)
    |> Ecto.Changeset.change(picked_at: DateTime.utc_now(), pick_state: "picked")
    |> Repo.update!()

    render_click(hinged)
    # A flash is a sentence and ends with a period.
    assert error?.("Already picked. Pick a different one from the comparison.")
    refute sent?.()
  end

  @tag spec: ["agents.proposals_multicam.tile_outcome", "agents.proposals.screens.review"]
  test "a card answer goes out without holding the page, and one that may still arrive leaves the card",
       ctx do
    round = create_round(ctx.project)
    asked = ready(hd(round.proposals), :stopped, %{"changed" => []})
    Chat.append(asked.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    agent = stand_in_agent(asked.project_id)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    label = fn -> tile(multicam_payload(view), asked).outcome["label"] end
    assert label.() == "Needs your answer"

    # The page keeps answering while the contender's agent holds the call. The
    # card shows the answer on its way instead of the options, so a second tap
    # cannot send it twice.
    view |> element("#proposal-question-#{asked.id} .kc-option", "Hinged") |> render_click()
    assert_receive {:agent_call, {:answer, "Hinged", false}}
    assert has_element?(view, "#proposal-answering-#{asked.id}", "Hinged")
    refute has_element?(view, "#proposal-question-#{asked.id}")
    assert label.() == "Needs your answer"
    # A second tap while the first answer is on its way does nothing. The
    # options are gone from the page by now, so the tap goes to the server
    # directly, as one sent before the page redrew would.
    render_click(view, "answer", %{"proposal" => asked.id, "answer" => "Sliding"})
    refute has_element?(view, "#flash-error")
    assert has_element?(view, "#proposal-answering-#{asked.id}", "Hinged")

    # The question is still in the fork's chat until the agent takes the answer.
    # Closing the board and opening it again keeps the answer on its way.
    view |> element("#comparison-close") |> render_click()
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#proposal-answering-#{asked.id}", "Hinged")
    refute has_element?(view, "#proposal-question-#{asked.id} .kc-option")
    # A tab still showing the options sends the same answer again.
    render_click(view, "answer", %{"proposal" => asked.id, "answer" => "Hinged"})
    refute has_element?(view, "#flash-error")

    send(agent, {:reply, :ok})
    render_async(view)
    refute_receive {:agent_call, _}
    refute has_element?(view, "#proposal-answering-#{asked.id}")
    refute has_element?(view, "#proposal-question-#{asked.id}")
    refute label.() == "Needs your answer"

    # It asks again, and this time the call ends without a reply.
    question = %{
      "kind" => "question",
      "id" => "q2",
      "text" => "Which hinge?",
      "options" => ["Pin"]
    }

    send(view.pid, {:round, {:progress, asked.project_id, :chat, question}})
    assert label.() == "Needs your answer"
    view |> element("#proposal-question-#{asked.id} .kc-option", "Pin") |> render_click()
    assert_receive {:agent_call, {:answer, "Pin", false}}
    send(agent, :exit)
    render_async(view)
    assert has_element?(view, "#flash-error", "Could not confirm your answer")
    refute has_element?(view, "#proposal-question-#{asked.id}")
    refute label.() == "Needs your answer"
  end

  @tag spec: ["agents.proposals.screens.review", "agents.proposals_multicam.tile_outcome"]
  test "a free-text question takes a typed answer on its card", ctx do
    round = create_round(ctx.project)
    asked = ready(hd(round.proposals), :stopped, %{"changed" => []})
    Chat.append(asked.project, :question, text: "What diameter are the vials?", options: [])
    agent = stand_in_agent(asked.project_id)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    form = "#proposal-answer-#{asked.id}"
    field = "#proposal-answer-text-#{asked.id}"
    label = fn -> tile(multicam_payload(view), asked).outcome["label"] end

    # One line of text and a submit button in one form, so Enter sends. The
    # browser holds back an empty field.
    assert has_element?(view, "#proposal-question-#{asked.id}", "What diameter are the vials?")
    assert has_element?(view, "#{form} input#{field}[type=text][required]")
    assert has_element?(view, "#{form} button#proposal-answer-send-#{asked.id}[type=submit]")

    # Blank text sends nothing and says nothing.
    view |> element(form) |> render_submit(%{"answer" => "  "})
    refute has_element?(view, "#proposal-answering-#{asked.id}")
    refute has_element?(view, "#flash-error")
    assert has_element?(view, field)

    # A refused answer comes back to the field.
    view |> element(form) |> render_submit(%{"answer" => " 12 mm "})
    assert_receive {:agent_call, {:answer, "12 mm", false}}
    assert has_element?(view, "#proposal-answering-#{asked.id}", "12 mm")
    refute has_element?(view, form)
    send(agent, {:reply, {:error, {:closed, "A pick is in progress"}}})
    render_async(view)
    assert has_element?(view, "#flash-error", "A pick is in progress")
    assert has_element?(view, "#{field}[value='12 mm']")
    assert label.() == "Needs your answer"
    view |> element("#flash-error button[aria-label=Dismiss]") |> render_click()
    refute has_element?(view, "#flash-error")

    # A confirmed answer leaves the card, and the next question starts empty.
    view |> element(form) |> render_submit(%{"answer" => "12 mm"})
    assert_receive {:agent_call, {:answer, "12 mm", false}}
    send(agent, {:reply, :ok})
    render_async(view)
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#proposal-question-#{asked.id}")
    refute label.() == "Needs your answer"

    question = %{"kind" => "question", "id" => "q2", "text" => "How many vials?", "options" => []}
    send(view.pid, {:round, {:progress, asked.project_id, :chat, question}})
    assert has_element?(view, "#{field}:not([value])")
  end

  @tag spec: "agents.proposals.screens.review"
  test "a pick claimed after the card's check stops the answer at the contender's agent", ctx do
    round = create_round(ctx.project)
    [asked, other] = round.proposals
    asked = ready(asked, :done, %{"changed" => [], "has_question" => true})
    other = ready(other)
    Chat.append(asked.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    parent_agent = stand_in_agent(ctx.project.id)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    hinged = element(view, "#proposal-question-#{asked.id} .kc-option", "Hinged")
    sent? = fn -> Enum.any?(Chat.history(asked.project, 20), &(&1["text"] == "Hinged")) end

    refused? = fn ->
      render_async(view)
      shown? = has_element?(view, "#flash-error", "A pick is in progress")
      render_hook(view, "lv:clear-flash", %{"key" => "error"})
      shown? and not sent?.() and Clay.Agent.status(asked.project_id) == :idle
    end

    # A pick mid-claim: it waits on the parent's agent while the answer reaches
    # the contender's.
    claim =
      Task.async(fn ->
        receive do: (:claim -> Proposals.pick(ctx.project, round.id, other.id))
      end)

    send(parent_agent, {:hold, claim.pid})
    send(claim.pid, :claim)
    assert_receive {:held, from}
    render_click(hinged)
    assert refused?.()
    GenServer.reply(from, :running)

    assert {:error, "Wait for your project's current turn to finish before picking"} =
             Task.await(claim)

    # A pick claimed while the answer waits for the contender's agent.
    [{fork_agent, _}] = Registry.lookup(Clay.AgentRegistry, asked.project_id)
    :sys.suspend(fork_agent)
    render_click(hinged)
    put_round_state(round, other, :picking)
    :sys.resume(fork_agent)
    assert refused?.()

    # Pick a different one reopens the round, and the answer reaches the agent.
    put_round_state(round, other, :repick)
    view |> element("#round-open-#{round.id}") |> render_click()
    view |> element("#comparison-repick") |> render_click()
    view |> element("#proposal-question-#{asked.id} .kc-option", "Hinged") |> render_click()
    assert_receive {:chat, %{"kind" => "user", "text" => "Hinged"}}, 2_000
    render_async(view)
    refute has_element?(view, "#proposal-question-#{asked.id}")
  end

  # Stands in for a project's agent. A status call reads idle unless it comes
  # from the process the test said to hold. Any other call goes to the test,
  # which replies or makes the agent go away.
  defp stand_in_agent(project_id) do
    test = self()

    agent =
      start_supervised!(
        {Task,
         fn ->
           {:ok, _} = Registry.register(Clay.AgentRegistry, project_id, nil)
           send(test, :stand_in_registered)
           stand_in(test, nil)
         end},
        id: {:stand_in_agent, project_id}
      )

    assert_receive :stand_in_registered
    agent
  end

  defp stand_in(test, held) do
    receive do
      {:hold, pid} ->
        stand_in(test, pid)

      {:"$gen_call", {^held, _} = from, :status} ->
        send(test, {:held, from})
        stand_in(test, nil)

      {:"$gen_call", from, :status} ->
        GenServer.reply(from, :idle)
        stand_in(test, held)

      {:"$gen_call", from, message} ->
        send(test, {:agent_call, message})

        receive do
          {:reply, reply} -> GenServer.reply(from, reply)
          :exit -> exit(:shutdown)
        end

        stand_in(test, held)
    end
  end

  # Writes the fields a pick, a Stop or the sweeper leaves, without running
  # them: the callers under test read only these fields. The swept round keeps
  # its forks, so the rule, not a missing copy, has to close its cards.
  defp put_round_state(round, winner, state) do
    at = DateTime.utc_now()

    fields =
      case state do
        state when state in [:picked, :repick] ->
          [picked_at: at, pick_state: "picked", picked_proposal_id: winner.id]

        :picking ->
          [pick_state: "picking"]

        :cancelled ->
          [cancelled_at: at]

        :swept ->
          [swept_at: at]

        _open_or_running ->
          []
      end

    blank = [
      picked_at: nil,
      pick_state: nil,
      picked_proposal_id: nil,
      cancelled_at: nil,
      swept_at: nil
    ]

    Repo.update!(Ecto.Changeset.change(Repo.reload!(round), Keyword.merge(blank, fields)))
    winner_state = if state == :running, do: :running, else: :done
    Repo.update!(Ecto.Changeset.change(Repo.reload!(winner), state: winner_state))
  end

  @tag spec: [
         "agents.proposals_multicam.tile_outcome",
         "agents.proposals.screens.review",
         "agents.proposals.screens.pick"
       ]
  test "the board, the cards, the stage tile and the Take events read one Take-is-closed rule in each round state",
       ctx do
    round = create_round(ctx.project)
    [asked, other] = round.proposals
    asked = ready(asked, :done, %{"has_question" => true})
    other = ready(other)
    Chat.append(asked.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    # An answer that passes the rule stops at the fork's allowance, so no turn starts.
    %Project{} = Projects.update(asked.project, allowance_pause: %{"reason" => "cost"})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    flash? = fn text ->
      shown? = has_element?(view, "#flash-error", text)
      render_hook(view, "lv:clear-flash", %{"key" => "error"})
      shown?
    end

    # An open board offers the control. A closed one does not, so the click a
    # stale page would send goes to the server directly.
    click = fn selector, text, event, params ->
      if has_element?(view, selector, text),
        do: view |> element(selector, text) |> render_click(),
        else: render_click(view, event, params)
    end

    rows = [
      open: {false, true},
      running: {false, true},
      picking: {false, false},
      picked: {false, false},
      repick: {true, true},
      cancelled: {false, true},
      swept: {false, false}
    ]

    Enum.each(rows, fn {state, {repick, open?}} ->
      put_round_state(round, other, state)
      view |> element("#round-open-#{round.id}") |> render_click()
      if repick, do: view |> element("#comparison-repick") |> render_click()

      closed = Outcome.closed(Proposals.round(ctx.project, round.id), repick)
      assert is_nil(closed) == open?, "#{state}: #{inspect(closed)}"

      # The cards, the board's controls and the count.
      assert has_element?(view, "#proposal-pick-#{asked.id}") == open?, "#{state}"
      assert has_element?(view, "#proposal-question-#{asked.id} .kc-option") == open?, "#{state}"
      assert has_element?(view, "#comparison-parts") == open?, "#{state}"
      assert has_element?(view, "#comparison-repick") == (state == :picked), "#{state}"

      # The stage tile, and the count that must agree with it. A recorded
      # pick's tile says it was the pick; the others say why Take is closed.
      tiles = Enum.map([asked, other], &tile(multicam_payload(view), &1).outcome)
      assert hd(tiles)["take"] == open?, "#{state}"
      [asked_tile, other_tile] = tiles
      assert open? or asked_tile["reason"] == closed, "#{state}"

      assert open? or
               other_tile["reason"] ==
                 if(state == :picked, do: "You picked this one", else: closed),
             "#{state}"

      takes = Enum.count(tiles, & &1["take"])

      # A closed board says why instead of counting none. An ended one says it ended.
      progress =
        cond do
          open? and state == :cancelled -> "Ended. #{takes} of 2 can still be picked"
          open? -> "#{takes} of 2 can be picked"
          state == :picking -> "Picking…"
          true -> "Saved comparison"
        end

      assert has_element?(view, "#comparison-progress", progress), "#{state}"
      assert open? or not has_element?(view, "#proposal-outcome-#{asked.id}"), "#{state}"

      # The events the cards send, each checked on the server. Answers count
      # against six turns a minute, so two open states leave them out.
      if state not in [:running, :cancelled] do
        click.("#proposal-question-#{asked.id} .kc-option", "Hinged", "answer", %{
          proposal: asked.id,
          answer: "Hinged"
        })

        render_async(view)

        assert flash?.(
                 if open?,
                   do: "That proposal is paused. Open it to continue.",
                   else: Compare.with_period(closed)
               ),
               "#{state}"
      end

      if not open? do
        click.("#proposal-pick-#{asked.id}", nil, "compare_pick", %{id: asked.id})
        assert flash?.(Compare.with_period(closed)), "#{state}"
      end

      click.("#comparison-parts", nil, "compare_pick", %{mode: "parts", round: round.id})
      assert has_element?(view, "#mixed-take-tray") == open?, "#{state}"
      assert open? or flash?.(Compare.with_period(closed)), "#{state}"
      render_hook(view, "compare_pick_close", %{})
    end)

    # A stale 1-click whole Take against a picking or swept round refuses cleanly.
    for state <- [:picking, :swept] do
      put_round_state(round, other, :open)
      view |> element("#round-open-#{round.id}") |> render_click()
      put_round_state(round, other, state)
      view |> element("#proposal-pick-#{asked.id}") |> render_click()
      closed = Outcome.closed(Proposals.round(ctx.project, round.id), true)
      assert closed in ["A pick is in progress", "This comparison is saved"], "#{state}"
      assert flash?.(Compare.with_period(closed)), "#{state}"
      assert Repo.reload!(round).picked_proposal_id == nil, "#{state}"
    end

    {:ok, proposal_page, _} = live(ctx.conn, ~p"/p/#{asked.project_id}")

    Enum.each(rows, fn {state, _} ->
      put_round_state(round, other, state)
      closed = Outcome.closed(Proposals.round(ctx.project, round.id), true)

      if not is_nil(closed) do
        # This page has not heard of the change, so its button may still show.
        if has_element?(proposal_page, "#proposal-banner-pick:not([disabled])"),
          do: proposal_page |> element("#proposal-banner-pick") |> render_click(),
          else: render_click(proposal_page, "compare_origin_pick", %{})

        assert has_element?(proposal_page, "#flash-error", closed), "#{state}"
        render_hook(proposal_page, "lv:clear-flash", %{"key" => "error"})
      end
    end)

    refute Enum.any?(Chat.history(asked.project, 20), &(&1["text"] == "Hinged"))
  end

  # The card's own check passes, and the contender's agent finds a pick holding
  # the round's lock as it takes the answer. Its reason ends without a period.
  @tag spec: "agents.proposals.screens.review"
  test "an answer the contender's agent refuses flashes its reason as a sentence", ctx do
    round = create_round(ctx.project)
    asked = ready(hd(round.proposals), :done, %{"has_question" => true})
    Chat.append(asked.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    lock = {{Proposals, ctx.project.id}, self()}
    true = :global.set_lock(lock, [node()])

    try do
      view |> element("#proposal-question-#{asked.id} .kc-option", "Hinged") |> render_click()
      render_async(view)
    after
      :global.del_lock(lock, [node()])
    end

    assert has_element?(view, "#flash-error", "A pick is in progress.")
    refute Enum.any?(Chat.history(asked.project, 20), &(&1["text"] == "Hinged"))
  end

  @tag spec: "agents.proposals_multicam.tile_outcome"
  test "a card's activity, usage or tool tick does not rebuild the stage payload", ctx do
    round = create_round(ctx.project)
    [first, second] = round.proposals
    done = ready(first)
    stopped = ready(second, :stopped)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    payload = multicam_payload(view)
    assert %{"label" => "Ready", "take" => true, "tone" => "pass"} = tile(payload, done).outcome

    progress = &send(view.pid, {:round, {:progress, &1.project_id, &2, &3}})

    tools = fn ->
      view
      |> element("#proposal-tools-#{done.id}")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.to_integer()
    end

    counted = tools.()
    multicam = {Compare, :multicam, 5}
    :erlang.trace_pattern(multicam, true, [:local])
    :erlang.trace(view.pid, true, [:call])

    try do
      progress.(done, :activity, %{"phase" => "thinking", "tools" => 3})
      progress.(done, :usage, %{"output_tokens" => 123})
      progress.(done, :chat, %{"kind" => "tool", "id" => "t1", "name" => "Read"})
      assert multicam_calls(view.pid) == 0
      # The ticks reached the cards: the board counts the tool call.
      assert tools.() == counted + 1

      question = %{"kind" => "question", "id" => "q1", "text" => "Which lid?", "options" => ["A"]}
      progress.(stopped, :chat, question)
      assert multicam_calls(view.pid) == 1
    after
      :erlang.trace(view.pid, false, [:call])
      :erlang.trace_pattern(multicam, false, [:local])
    end

    assert %{"label" => "Needs your answer", "tone" => "warn"} =
             tile(multicam_payload(view), stopped).outcome
  end

  @tag spec: "agents.proposals_multicam.tile_outcome"
  test "a streamed Main render checks Main on its first part and when it settles", ctx do
    round = create_round(ctx.project)
    done = ready(hd(round.proposals))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert multicam_payload(view)["main_label"] == "Main · reference"

    moved =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [30, 30, 30]}
      })

    :ok = Scene.save(ctx.project, %Scene{objects: [moved]})
    partial = Map.put(manifest(ctx.project, "moved"), "rendering", true)
    main_state = {Clay.Proposals.Outcome, :main_state, 2}
    :erlang.trace_pattern(main_state, true, [:local])
    :erlang.trace(view.pid, true, [:call])

    try do
      # The first part lands: Main's sources are final, so the tiles say so
      # even if the render dies before it settles.
      send(view.pid, {:viewer, :scene, partial})
      assert traced_calls(view.pid, main_state) == 1

      assert multicam_payload(view)["main_label"] ==
               "Main now, changed since this comparison started"

      for _ <- 1..3, do: send(view.pid, {:viewer, :scene, partial})
      assert traced_calls(view.pid, main_state) == 0

      send(view.pid, {:viewer, :scene, manifest(ctx.project, "settled")})
      assert traced_calls(view.pid, main_state) == 1
    after
      :erlang.trace(view.pid, false, [:call])
      :erlang.trace_pattern(main_state, false, [:local])
    end

    assert %{"label" => "Collides with Main", "take" => false} =
             tile(multicam_payload(view), done).outcome
  end

  @tag spec: ["agents.proposals_multicam.tile_outcome", "agents.proposals.screens.review"]
  test "a contender's question names its proposal with each answer and refuses a forged one",
       ctx do
    round = create_round(ctx.project)
    asked = ready(hd(round.proposals), :done, %{"changed" => []})
    question = %{"text" => "Which lid?", "options" => ["Hinged", "Sliding"]}

    card =
      render_component(&ClayWeb.Chat.Question.open_question/1,
        id: "proposal-question-#{asked.id}",
        question: question,
        project: asked.project,
        value: %{proposal: asked.id}
      )
      |> LazyHTML.from_fragment()

    option = LazyHTML.query(card, "#proposal-question-#{asked.id} [phx-value-answer='Hinged']")
    assert [push] = LazyHTML.attribute(option, "phx-click")
    assert push =~ asked.id
    refute ClayWeb.Chat.Question.picked?(question, "Delete everything")

    Chat.append(asked.project, :question, text: "Which lid?", options: ["Hinged", "Sliding"])
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_click(view, "answer", %{"proposal" => asked.id, "answer" => "Delete everything"})
    render_async(view)
    assert has_element?(view, "#flash-error", "That question is no longer open")
    assert has_element?(view, "#proposal-question-#{asked.id}")
    refute Enum.any?(Chat.history(asked.project, 20), &(&1["text"] == "Delete everything"))
  end

  @tag spec: "agents.proposals_multicam.copy_checks"
  test "a contender's discarded draft leaves its tile after one rebuild", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "working")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    source = fn -> hd(multicam_payload(view)["contenders"])["source"] end
    assert source.() == "draft:" <> draft["id"]

    multicam = {Compare, :multicam, 5}
    :erlang.trace_pattern(multicam, true, [:local])
    :erlang.trace(view.pid, true, [:call])

    try do
      :ok = Clay.Workpad.Drafts.discard(proposal.project, draft["id"])
      assert multicam_calls(view.pid) == 1
    after
      :erlang.trace(view.pid, false, [:call])
      :erlang.trace_pattern(multicam, false, [:local])
    end

    assert source.() == "main"
  end

  @tag spec: "agents.proposals_multicam.copy_checks"
  test "a discard changes the payload of a tile whose draft opened after it was built", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    before = hd(multicam_payload(view)["contenders"])
    assert before["source"] == "main"

    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    :ok = Clay.Workpad.Drafts.discard(proposal.project, draft["id"])

    # The files read the same as before, so only `discarded` tells the browser to redraw.
    assert hd(multicam_payload(view)["contenders"]) == Map.put(before, "discarded", [draft["id"]])
  end

  @tag spec: "agents.proposals_multicam.tile_source"
  test "the stage lists every discarded draft through a refresh and a reload", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    discarded = fn view -> hd(multicam_payload(view)["contenders"])["discarded"] end

    ids =
      for name <- ["First latch", "Second latch"] do
        {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, name)
        :ok = Clay.Workpad.Drafts.discard(proposal.project, draft["id"])
        draft["id"]
      end

    assert discarded.(view) == Enum.sort(ids)
    # A turn's start, end or stop reloads the round's cards from the database.
    send(view.pid, {:round, round.id})
    assert discarded.(view) == Enum.sort(ids)
    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert discarded.(reloaded) == Enum.sort(ids)
  end

  @tag spec: ["agents.proposals_multicam.tile_source", "clay.studio_cues.owner_bridge"]
  test "a contender page handled after a discard carries none of that draft's cues", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, gone} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    {:ok, going} = Clay.Workpad.Drafts.open(proposal.project, "Second latch")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    sub = :sys.get_state(view.pid).socket.assigns.contender_subscriptions[proposal.project_id]

    cue = fn feed, seq, kind ->
      %{
        project_id: proposal.project_id,
        turn_id: "late",
        feed_id: feed,
        kind: kind,
        generation: 1,
        seq: seq,
        result: %{"id" => "latch"}
      }
    end

    # Delivery sent this page while both drafts were open. Then the contender
    # discarded one, and a discard of the other reserved its id and is still
    # removing its folder.
    :ok = Clay.Workpad.Drafts.discard(proposal.project, gone["id"])
    File.write!(Project.path(proposal.project, "drafts/.discarded-#{going["id"]}"), "")

    page = %{
      project_id: proposal.project_id,
      turn_id: "late",
      from_seq: 1,
      through_seq: 4,
      snapshot: true,
      cues: [
        cue.("draft:" <> gone["id"], 1, :part_completed),
        cue.("draft:" <> going["id"], 2, :part_completed),
        cue.("draft:" <> gone["id"], 3, :render_completed),
        cue.("main", 4, :render_completed)
      ],
      chapter_cues: [cue.("draft:" <> going["id"], 1, :part_completed)]
    }

    send(view.pid, {:studio_cues, sub.ref, page})
    contender = proposal.project_id

    assert_push_event(view, "studio:cues", %{contender_id: ^contender, turn_id: "late"} = pushed)
    assert Enum.map(pushed.cues, & &1.feed_id) == ["main"]
    assert pushed.chapter_cues == []
    assert Map.keys(pushed.manifests) == ["main"]
  end

  @tag spec: "agents.proposals_multicam.tile_source"
  test "a tile keeps its rendered draft while a newer one opens and shows Main when it breaks",
       ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    # An older draft that still reads tells "show Main" from "skip the broken
    # draft": skipping would show this one. The drafts list orders by the newest
    # edit in whole seconds, so its files are dated a minute back to keep it last.
    {:ok, older} = Clay.Workpad.Drafts.open(proposal.project, "Older latch")
    older_target = Clay.Workpad.Drafts.project(proposal.project, older)
    :ok = Scene.save(older_target, %Scene{})
    manifest(older_target, "older")

    for file <- Path.wildcard(Path.join(older_target.dir, "**"), match_dot: true),
        File.regular?(file),
        do: File.touch!(file, System.os_time(:second) - 60)

    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "working")
    {:ok, _} = Clay.Workpad.Drafts.open(proposal.project, "Next latch")

    # The newer draft has not rendered, so it has nothing to show yet.
    assert %{source: source, manifest: %{"version" => "working"}} =
             staged_tile(ctx.project, round.id, proposal)

    assert source == "draft:" <> draft["id"]

    File.write!(Project.path(target, "scene.json"), "{")

    assert %{source: "main", manifest: %{"version" => "proposal"}} =
             staged_tile(ctx.project, round.id, proposal)
  end

  # A discard reserves the id before it removes the folder. In between, the
  # draft still reads and has rendered, and its tile must already show Main.
  @tag spec: "agents.proposals_multicam.tile_source"
  test "a tile shows Main while its draft's discard is under way", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "working")

    assert %{source: source, manifest: %{"version" => "working"}} =
             staged_tile(ctx.project, round.id, proposal)

    assert source == "draft:" <> draft["id"]

    File.write!(Project.path(proposal.project, "drafts/.discarded-#{draft["id"]}"), "")
    id = draft["id"]

    assert %{source: "main", manifest: %{"version" => "proposal"}, discarded: [^id]} =
             staged_tile(ctx.project, round.id, proposal)
  end

  @tag spec: "agents.proposals_multicam.shared_camera"
  test "leaving a contender's card reads its working draft again", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    source = fn -> hd(multicam_payload(view)["contenders"])["source"] end
    assert source.() == "main"

    view |> element("#area-proposal-#{proposal.id}") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=true]")

    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "working")

    view |> element("#area-main") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=false]")
    assert source.() == "draft:" <> draft["id"]
  end

  # Printing a contender pauses the stage like its card does. The stage's own
  # resume button leaves Print, so the tiles come back with what the contender
  # did meanwhile.
  @tag spec: "agents.proposals_multicam.shared_camera"
  test "leaving a contender's print view reads its working draft again", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    source = fn -> hd(multicam_payload(view)["contenders"])["source"] end
    assert source.() == "main"

    view |> element("#print-button") |> render_click()
    view |> form("#print-source", source: "proposal-#{proposal.id}") |> render_change()
    assert has_element?(view, "#viewer[data-area='proposal-#{proposal.id}']")
    # The contender's card opened with it: the header hides History.
    refute has_element?(view, "#menu-history")
    assert has_element?(view, "#multicam-state[data-paused=true]")

    {:ok, draft} = Clay.Workpad.Drafts.open(proposal.project, "Working latch")
    target = Clay.Workpad.Drafts.project(proposal.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "working")

    view |> element("#multicam-resume") |> render_click()
    refute has_element?(view, "#print")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#multicam-state[data-paused=false]")
    assert source.() == "draft:" <> draft["id"]

    # A contender whose scene does not read opens no card, and its print view
    # still pauses the stage.
    File.write!(Scene.path(proposal.project), "not json")
    view |> element("#print-button") |> render_click()
    view |> form("#print-source", source: "proposal-#{proposal.id}") |> render_change()
    assert has_element?(view, "#viewer[data-area='proposal-#{proposal.id}']")
    assert has_element?(view, "#menu-history")
    assert has_element?(view, "#multicam-state[data-paused=true]")
    view |> element("#print-done") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=false]")
  end

  # A start waits for Main's render, and the person can close the sheet and open
  # Print meanwhile. The round lands on Talk, so Print and its source must go.
  # Before, the source stayed on under the chat tab and Resume could not leave it.
  @tag spec: "agents.proposals_multicam.shared_camera"
  test "a start that lands while Print shows a draft leaves Print and goes live", ctx do
    {:ok, draft} = Clay.Workpad.Drafts.open(ctx.project, "Lid draft")
    target = Clay.Workpad.Drafts.project(ctx.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "draft")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    test = self()

    # Holding Main's render lock keeps the start waiting.
    holder =
      start_supervised!(
        {Task,
         fn ->
           :global.trans({{Assembly, ctx.project.dir}, self()}, fn ->
             send(test, :locked)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :locked
    # The composer's hook sends compare_request and the sheet's hook runs its
    # on_close, compare_close. No element carries either event.
    render_hook(view, "compare_request", %{"text" => "A slim case"})

    view
    |> form("#compare-form", %{"request" => "A slim case", "lineup" => form_lineup()})
    |> render_submit()

    render_hook(view, "compare_close", %{})
    view |> element("#print-button") |> render_click()
    view |> form("#print-source", source: draft["id"]) |> render_change()
    assert has_element?(view, "#print")
    send(holder, :release)
    render_async(view, 30_000)

    assert has_element?(view, "#comparison-board")
    refute has_element?(view, "#print")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#multicam-state[data-paused=false]")
    refute has_element?(view, "#multicam-resume")
  end

  # A pick from another tab moves this page to Talk. A contender's print source
  # must end with it, or the viewer stays read-only on that contender and Main's
  # changes never reach it. A start after it must open live.
  @tag spec: "agents.proposals_multicam.shared_camera"
  test "a pick from another tab ends this page's print source", ctx do
    round = create_round(ctx.project)
    [first, _second] = Enum.map(round.proposals, &ready/1)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#print-button") |> render_click()
    view |> form("#print-source", source: "proposal-#{first.id}") |> render_change()

    {:ok, _} = Proposals.pick(ctx.project, round.id, first.id, switch_agent: false)
    refute has_element?(view, "#print")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#multicam-state[data-paused=false]")

    # The composer's hook sends compare_request; no element carries it.
    render_hook(view, "compare_request", %{"text" => "A slim case"})

    view
    |> form("#compare-form", %{"request" => "A slim case", "lineup" => form_lineup()})
    |> render_submit()

    render_async(view, 30_000)
    assert has_element?(view, "#comparison-board")
    refute has_element?(view, "#viewer[data-area]")
    assert has_element?(view, "#multicam-state[data-paused=false]")
  end

  # A card closes back to the tab it opened from, but the round's board and its
  # Take live on Talk. Back to live comparison must land there from any tab.
  @tag spec: "agents.proposals_multicam.shared_camera"
  test "Back to live comparison from a card opened on Parts lands on Talk", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals), :running)
    {:ok, draft} = Clay.Workpad.Drafts.open(ctx.project, "Lid draft")
    target = Clay.Workpad.Drafts.project(ctx.project, draft)
    :ok = Scene.save(target, %Scene{})
    manifest(target, "draft")

    for chip <- ["#area-proposal-#{proposal.id}", "#area-#{draft["id"]}"] do
      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}?tab=objects")
      view |> element(chip) |> render_click()
      assert has_element?(view, "#multicam-state[data-paused=true]"), chip
      view |> element("#multicam-resume") |> render_click()

      assert has_element?(view, "#talk-history"), chip
      assert has_element?(view, "#comparison-board"), chip
      refute has_element?(view, "#parts-sections"), chip
      assert has_element?(view, "#multicam-state[data-paused=false]"), chip
    end
  end

  # The resume button reopens the round. During a repick it must keep the
  # repick, or every tile reads Already picked and Take refuses.
  @tag spec: "agents.proposals_multicam.shared_camera"
  test "Back to live comparison during a repick keeps Take open", ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)
    {:ok, round} = Proposals.pick(ctx.project, round.id, first.id, switch_agent: false)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#round-repick-#{round.id}") |> render_click()
    assert %{"take" => true} = tile(multicam_payload(view), second).outcome

    view |> element("#area-proposal-#{second.id}") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=true]")
    view |> element("#multicam-resume") |> render_click()

    assert has_element?(view, "#multicam-state[data-paused=false]")
    assert %{"take" => true} = tile(multicam_payload(view), second).outcome
    view |> element("#multicam-take-#{second.id}") |> render_click()
    assert await_pick(ctx.project, round.id).picked_proposal_id == second.id
  end

  # Another tab claims the pick before this tab's Take arrives.
  # The Take rule refuses the click, and the fresh round reaches the stage, so
  # every tile closes Take while it runs.
  @tag spec: "agents.proposals_multicam.tile_outcome"
  test "a Take that finds a pick in progress closes every tile's Take", ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert %{"take" => true} = tile(multicam_payload(view), first).outcome

    # A claim this page has not heard of yet: no broadcast reaches it.
    Repo.update!(Ecto.Changeset.change(round, pick_state: "picking"))
    view |> element("#multicam-take-#{first.id}") |> render_click()

    assert has_element?(view, "#flash-error", "A pick is in progress")
    payload = multicam_payload(view)

    for proposal <- [first, second] do
      assert %{"take" => false, "reason" => "A pick is in progress", "tone" => "neutral"} =
               tile(payload, proposal).outcome
    end
  end

  # A proposal whose copy is gone has no tile, and the two after it share a
  # label. Their tiles' letters must match the Take tray's, or a person who
  # maps tray B to tile B takes the other twin's parts.
  @tag spec: "agents.proposals_multicam.tile_outcome"
  test "a tile keeps its letter in the round when a proposal before it has no tile", ctx do
    round = create_round(ctx.project)
    gone = %{hd(round.proposals) | id: Ecto.UUID.generate(), project: nil}
    twins = Enum.map(round.proposals, &%{&1 | backend: "claude", model: nil, effort: nil})
    round = %{round | proposals: [gone | twins]}

    payload = Compare.multicam(Compare.stage_round(round), %{})
    assert Enum.map(payload.contenders, & &1.proposal_id) == Enum.map(twins, & &1.id)
    assert Enum.map(payload.contenders, & &1.letter) == ["B", "C"]

    assert Enum.map(twins, &Compare.source_label(round, &1.id)) ==
             Enum.map(payload.contenders, &(&1.letter <> " · " <> &1.label))
  end

  defp multicam_calls(pid), do: traced_calls(pid, {Compare, :multicam, 5})

  # Counts the traced calls to `mfa` the view made since the last count.
  defp traced_calls(pid, {module, function, _arity}) do
    _ = :sys.get_state(pid)
    barrier = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^barrier}
    {:messages, messages} = Process.info(self(), :messages)
    calls = for {:trace, ^pid, :call, {^module, ^function, _}} = call <- messages, do: call
    for call <- calls, do: assert_received(^call)
    length(calls)
  end

  defp multicam_payload(view) do
    view
    |> element("#multicam-state")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-round")
    |> hd()
    |> Jason.decode!()
  end

  defp tile(payload, proposal) do
    row = Enum.find(payload["contenders"], &(&1["proposal_id"] == proposal.id))
    %{outcome: row["outcome"]}
  end

  # A contender's tile as the stage builds it. The page passes the cut round, so
  # a tile field read from a dropped metric fails here.
  defp staged_tile(project, round_id, proposal) do
    project
    |> Proposals.round(round_id)
    |> Compare.stage_round()
    |> Compare.multicam(%{})
    |> Map.fetch!(:contenders)
    |> Enum.find(&(&1.project_id == proposal.project_id))
  end

  @tag spec: "agents.proposals_multicam.review"
  test "chat rows name models and efforts and chips distinguish efforts of the same model", ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)

    first =
      Repo.update!(
        Ecto.Changeset.change(first,
          backend: "claude",
          model: Enum.find(Clay.Agent.Catalog.models("claude"), &(&1.label == "Opus 5.5")).id,
          effort: "low"
        )
      )

    for model <- [
          Enum.find(Clay.Agent.Catalog.models("claude"), &(&1.label == "Opus 5.5")).id,
          "claude-haiku-5-5"
        ] do
      second =
        Repo.update!(
          Ecto.Changeset.change(second, backend: "claude", model: model, effort: "high")
        )

      {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

      for proposal <- [first, second] do
        assert has_element?(view, "#round-agent-#{proposal.id}", Compare.label(proposal))
        chip = if first.model == second.model, do: proposal, else: %{proposal | effort: nil}
        assert has_element?(view, "#area-proposal-#{proposal.id}", Compare.label(chip))
      end

      GenServer.stop(view.pid)
    end
  end

  @tag spec: ["agents.proposals.screens.durable_pick", "agents.proposals_multicam.whole_take"]
  test "replacing a pick keeps the engine's conflict words visible when a repick fails",
       ctx do
    round = create_round(ctx.project)
    [first, second] = Enum.map(round.proposals, &ready/1)

    {:ok, round} = Proposals.pick(ctx.project, round.id, first.id, switch_agent: false)

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#round-repick-#{round.id}") |> render_click()
    assert has_element?(view, "#proposal-pick-#{second.id}:not([disabled])")

    message =
      "You changed cube after picking. Undo your pick first, or keep your edit and start a new comparison."

    Repo.update!(Ecto.Changeset.change(round, pick_state: "failed", pick_error: message))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#comparison-pick-failed", message)
    assert has_element?(view, "#round-pick-error-#{round.id}", message)
  end

  @tag spec: ["agents.proposals.screens.pick", "agents.proposals.screens.review"]
  test "inherited parts do not make a proposal pickable and cards show the latest draft picture",
       ctx do
    inherited =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "name" => "Small cube",
        "role" => "part",
        "source" => %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}
      })

    :ok = Scene.save(ctx.project, %Scene{objects: [inherited]})
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready = ready(proposal)
    Repo.update!(Ecto.Changeset.change(ready, metrics: Map.put(ready.metrics, "changed", false)))

    for name <- ["main.png", "study.png"],
        do: File.write!(Project.path(proposal.project, name), <<137, 80, 78, 71>>)

    Chat.append(proposal.project, :pad_item, source: "show", pictures: [".clay/main.png"])

    Chat.append(proposal.project, :pad_item,
      source: "show",
      pictures: [".clay/study.png"],
      area_id: "study"
    )

    Chat.append(proposal.project, :question, text: "What diameter are the vials?", options: [])
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#proposal-pick-#{proposal.id}[disabled]")

    assert has_element?(
             view,
             "#proposal-pick-reason-#{proposal.id}",
             "No change to your design"
           )

    for changed <- [nil, []] do
      Repo.update!(
        Ecto.Changeset.change(ready, metrics: Map.put(ready.metrics, "changed", changed))
      )

      Chat.broadcast(ctx.project.id, {:round, round.id})
      render(view)

      message =
        if is_nil(changed),
          do: "Changes in Main not confirmed yet",
          else: "No change to your design"

      assert has_element?(view, "#proposal-pick-reason-#{proposal.id}", message)
    end

    assert has_element?(view, "#proposal-#{proposal.id} img[src*='study.png']")
    refute has_element?(view, "#proposal-#{proposal.id} img[src*='main.png']")
    assert has_element?(view, "#proposal-status-#{proposal.id}", "Asked a question")
    assert has_element?(view, "#proposal-question-#{proposal.id}", "What diameter")

    Chat.append(proposal.project, :user, text: "Use 12 mm")

    :ok =
      Scene.save(proposal.project, %Scene{
        objects: [%{inherited | source: Map.put(inherited.source, "size", [12, 12, 12])}]
      })

    Repo.update!(
      Ecto.Changeset.change(ready,
        metrics: Map.merge(ready.metrics, %{"changed" => true, "uncopied" => ["Latch study"]})
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#proposal-pick-reason-#{proposal.id}")
    assert has_element?(view, "#proposal-pick-#{proposal.id}:not([disabled])")
    refute has_element?(view, "#proposal-question-#{proposal.id}")

    assert {:ok, %{drafts: ["Latch study"]}} =
             Compare.take_preview(round, %{Repo.reload!(ready) | project: ready.project})

    view |> element("#proposal-pick-#{proposal.id}") |> render_click()
    assert await_pick(ctx.project, round.id).picked_proposal_id == proposal.id
  end

  @tag spec: "agents.proposals.screens.review"
  test "check timeouts show the unknown reason and failures name the check", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))

    unknown = %{
      "pass" => 0,
      "warn" => 1,
      "fail" => 0,
      "items" => [
        %{
          "check" => "checks",
          "pass" => nil,
          "detail" => "Checks timed out. Their result is unknown"
        }
      ]
    }

    Repo.update!(
      Ecto.Changeset.change(proposal, metrics: Map.put(proposal.metrics, "checks", unknown))
    )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#proposal-checks-#{proposal.id}", "Their result is unknown")
    refute has_element?(view, "#proposal-checks-#{proposal.id}", "Warn 1")

    checks = %{
      "pass" => 1,
      "warn" => 0,
      "fail" => 1,
      "items" => [%{"check" => "render", "pass" => false, "detail" => "The lid could not render"}]
    }

    Repo.update!(
      Ecto.Changeset.change(proposal, metrics: Map.put(proposal.metrics, "checks", checks))
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)

    assert has_element?(
             view,
             "#proposal-check-details-#{proposal.id}",
             "Render: The lid could not render"
           )
  end

  defp nothing_to_take(round) do
    for p <- round.proposals do
      p = Repo.reload!(p)
      Repo.update!(Ecto.Changeset.change(p, metrics: Map.put(p.metrics, "changed", false)))
    end

    round
  end

  @tag spec: ["agents.proposals.screens.review", "agents.proposals.screens.end"]
  test "an ended comparison stays closed after reload but its row still opens it", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-end", "End comparison")
    assert has_element?(view, "#multicam-end[data-label='End comparison']")

    view |> element("#multicam-end") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}")
    refute has_element?(view, "#comparison-end-sheet[data-show=true]")
    assert Proposals.round(ctx.project, round.id).cancelled_at

    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    refute has_element?(reloaded, "#comparison-board")
    refute has_element?(reloaded, "#multicam-end")
    assert has_element?(reloaded, "#chat-panel:not(.hidden)")
    reloaded |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(reloaded, "#comparison-board")
    assert has_element?(reloaded, "#multicam-end[data-label=Close]")
    refute has_element?(reloaded, "#comparison-end")
  end

  @tag spec: ["agents.proposals.screens.end", "agents.proposals_multicam.review"]
  test "closing the board leaves the round open for the next visit", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#comparison-close") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}")
    refute Proposals.round(ctx.project, round.id).cancelled_at

    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(reloaded, "#comparison-board")
    assert has_element?(reloaded, "#multicam-end[data-label='End comparison']")
  end

  @tag spec: "agents.proposals.screens.end"
  test "a new round ends the finished one before it, so ending the new one leaves none", ctx do
    first = ctx.project |> create_round() |> nothing_to_take()
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#comparison-close") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}")
    refute Proposals.round(ctx.project, first.id).cancelled_at

    second = ctx.project |> create_round() |> nothing_to_take()
    assert Proposals.round(ctx.project, first.id).cancelled_at

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#round-open-#{second.id}")
    view |> element("#comparison-end") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}")
    assert Proposals.round(ctx.project, second.id).cancelled_at

    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    refute has_element?(reloaded, "#comparison-board")
    refute has_element?(reloaded, "#multicam-end")
  end

  # After a Take on Clay Local, round 66999655's row landed under the newest
  # round, then was gone after a reload: Talk had never loaded it.
  @tag spec: "agents.proposals_multicam.review"
  test "a round update leaves out a row Talk has not loaded", ctx do
    round = create_round(ctx.project)
    # Push the round's row past Talk's first page.
    for n <- 1..45, do: Chat.append(ctx.project, :user, text: "Note #{n}")

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-board")
    refute has_element?(view, "#round-#{round.id}")

    send(view.pid, {:history, :changed})
    send(view.pid, {:round, round.id})
    refute has_element?(view, "#round-#{round.id}")
  end

  @tag spec: "agents.proposals.screens.end"
  test "ending a round that still has a proposal to take asks first", ctx do
    round = create_round(ctx.project)
    [first, second] = round.proposals
    nothing_to_take(%{round | proposals: [second]})
    ready(first)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-progress", "1 of 2 can be picked")
    refute has_element?(view, "#round-ended-#{round.id}")

    view |> element("#comparison-end") |> render_click()

    assert has_element?(
             view,
             "#comparison-end-sheet[data-show=true] #comparison-end-ready",
             "1 proposal can still be taken."
           )

    assert has_element?(view, "#comparison-end-sheet #comparison-end-sheet-title")
    refute has_element?(view, "#comparison-end-sheet button", "Done")
    refute Proposals.round(ctx.project, round.id).cancelled_at

    view |> element("#comparison-end-keep") |> render_click()
    refute has_element?(view, "#comparison-end-sheet[data-show=true]")
    # The body stays while the sheet slides away, so it never shows its loading skeleton.
    assert has_element?(view, "#comparison-end-sheet[data-show=false] #comparison-end-keep")
    assert has_element?(view, "#comparison-board")
    refute Proposals.round(ctx.project, round.id).cancelled_at

    view |> element("#multicam-end") |> render_click()

    view
    |> element("#comparison-end-sheet[data-show=true] #comparison-end-confirm")
    |> render_click()

    assert_patch(view, ~p"/p/#{ctx.project.id}")
    refute has_element?(view, "#comparison-board")
    assert Proposals.round(ctx.project, round.id).cancelled_at
    # The closing sheet keeps the count it asked about instead of reading 0.
    assert has_element?(
             view,
             "#comparison-end-sheet[data-show=false] #comparison-end-ready",
             "1 proposal can still be taken."
           )

    # A toast confirms the end, and the round's Talk row and its board say it
    # ended. Take stays open on what can still be taken.
    assert has_element?(view, "#flash-info", "Comparison ended.")
    assert has_element?(view, "#round-ended-#{round.id}", "Ended")
    # A finished mark, not the clock that reads as pending.
    assert has_element?(view, "#round-ended-#{round.id} .hero-check-mini")
    refute has_element?(view, "#round-ended-#{round.id} .hero-clock-mini")
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#comparison-progress", "Ended. 1 of 2 can still be picked")
  end

  @tag spec: "agents.proposals.screens.end"
  test "while a proposal runs the control stops them all and keeps the round in view", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    [first | _] = round.proposals
    Repo.update!(Ecto.Changeset.change(Repo.reload!(first), state: :running))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-end", "Stop all")
    assert has_element?(view, "#multicam-end[data-label='Stop all']")

    view |> element("#multicam-end") |> render_click()
    assert Proposals.round(ctx.project, round.id).cancelled_at
    assert has_element?(view, "#comparison-board")
    refute has_element?(view, "#comparison-end")
    assert has_element?(view, "#multicam-end[data-label=Close]")

    # The stopped round in view still opens its part choices.
    view |> element("#comparison-parts") |> render_click()
    assert has_element?(view, "#mixed-take-tray")
    refute has_element?(view, "#flash-error")
  end

  @tag spec: "agents.proposals.screens.end"
  test "the end control follows the round's state" do
    now = DateTime.utc_now()

    round = fn fields, states ->
      struct(Proposals.Round, [
        {:proposals, Enum.map(states, &%Proposals.Proposal{state: &1})} | fields
      ])
    end

    finish = {"End comparison", "compare_end"}
    stop_all = {"Stop all", "compare_stop"}
    close = {"Close", "compare_board_close"}

    for {name, round, ender, stage} <- [
          {"open, finished", round.([], [:done, :failed]), finish, finish},
          {"open, running", round.([], [:done, :running]), stop_all, stop_all},
          {"being picked", round.([pick_state: "picking"], [:done, :running]), nil, nil},
          {"picked", round.([pick_state: "picked", picked_at: now], [:done, :done]), nil, close},
          {"saved", round.([swept_at: now], [:done, :done]), nil, close},
          {"stopped, finished", round.([cancelled_at: now], [:stopped, :done]), nil, close},
          {"stopped, running again", round.([cancelled_at: now], [:done, :running]), stop_all,
           stop_all}
        ] do
      assert {name, Compare.ender(round), Compare.stage_control(round)} == {name, ender, stage}
    end

    assert {Compare.ender(nil), Compare.stage_control(nil)} == {nil, nil}
    assert Proposals.Round.open?(%Proposals.Round{})
    refute Proposals.Round.open?(%Proposals.Round{cancelled_at: now})
  end

  @tag spec: "agents.proposals.screens.end"
  test "a stopped round whose proposal runs again offers Stop all, then Close", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    [first | _] = round.proposals
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#comparison-end") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}")
    assert Proposals.round(ctx.project, round.id).cancelled_at

    # An answer on the reopened round's card restarts its agent.
    view |> element("#round-open-#{round.id}") |> render_click()
    Repo.update!(Ecto.Changeset.change(Repo.reload!(first), state: :running))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#comparison-end", "Stop all")
    assert has_element?(view, "#multicam-end[data-label='Stop all']")

    view |> element("#multicam-end") |> render_click()
    assert Repo.reload!(first).state == :stopped
    assert has_element?(view, "#multicam-end[data-label=Close]")
  end

  @tag spec: "agents.proposals.screens.end"
  test "the end sheet keeps its count current and closes when a pick starts or finishes from another tab",
       ctx do
    round = create_round(ctx.project)
    [first, second] = round.proposals
    nothing_to_take(%{round | proposals: [second]})
    ready(first)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#comparison-end") |> render_click()

    assert has_element?(
             view,
             "#comparison-end-sheet[data-show=true] #comparison-end-ready",
             "1 proposal can still be taken."
           )

    ready(second)
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#comparison-end-ready", "2 proposals can still be taken.")

    # Another tab starts a pick. The sheet closes rather than offer an end the
    # server refuses.
    Repo.update!(Ecto.Changeset.change(Repo.reload!(round), pick_state: "picking"))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#comparison-end-sheet[data-show=true]")
    refute has_element?(view, "#multicam-end")

    # Reset back to open, reopen the sheet, then pick from another tab.
    Repo.update!(Ecto.Changeset.change(Repo.reload!(round), pick_state: "idle"))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    view |> element("#comparison-end") |> render_click()
    assert has_element?(view, "#comparison-end-sheet[data-show=true]")

    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(round),
        pick_state: "picked",
        picked_proposal_id: first.id,
        picked_at: DateTime.utc_now()
      )
    )

    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#comparison-end-sheet[data-show=true]")
  end

  @tag spec: "agents.proposals.screens.end"
  test "an area view pauses the stage and Back to live comparison returns its end control",
       ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready(proposal)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    # Another Talk tab with no card open keeps the round and its end control.
    view |> element("#tab-objects") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=false]")
    assert has_element?(view, "#multicam-end[data-label='End comparison']")

    view |> element("#area-proposal-#{proposal.id}") |> render_click()
    view |> element("#tab-objects") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=true]")
    refute has_element?(view, "#comparison-end")

    view |> element("#multicam-resume") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=false]")
    assert has_element?(view, "#multicam-end[data-label='End comparison']")
  end

  # Parts opens with the parent's cube selected. Each step patches the URL.
  defp select_parent_cube(view, project) do
    view |> element("#tab-objects") |> render_click()
    assert_patch(view, ~p"/p/#{project.id}?tab=objects")
    view |> element("#row-cube .obj-hit") |> render_click()
    assert_patch(view, ~p"/p/#{project.id}?sel=cube&tab=objects")
  end

  defp parent_cube(project) do
    cube = %{"type" => "primitive", "shape" => "box", "size" => [20, 20, 20]}

    part =
      Clay.Scene.Object.from_map(%{
        "id" => "cube",
        "name" => "Cube",
        "role" => "part",
        "source" => cube
      })

    :ok = Scene.save(project, %Scene{objects: [part]})
  end

  @tag spec: "agents.proposals.screens.end"
  test "ending from Parts keeps the Talk tab and the selection", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    parent_cube(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    select_parent_cube(view, ctx.project)
    assert has_element?(view, "#parts-compare-sources")

    view |> element("#multicam-end[data-label='End comparison']") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}?sel=cube&tab=objects")
    assert Proposals.round(ctx.project, round.id).cancelled_at
    refute has_element?(view, "#multicam-end")
    assert has_element?(view, "#tab-objects[aria-selected=true]")
    assert has_element?(view, "#object-form-cube")
    # The ended round no longer offers part choices.
    refute has_element?(view, "#parts-compare-sources")

    # A part-choice click sent before the button left does not reopen the round.
    render_hook(view, "compare_pick", %{"mode" => "parts", "round" => round.id})
    assert has_element?(view, "#flash-error", "not available for part choices")
    refute has_element?(view, "#mixed-take-tray")
    refute has_element?(view, "#multicam-end")
  end

  @tag spec: "agents.proposals.screens.end"
  test "a part choice for an ended round stays refused while another round is in view", ctx do
    first = ctx.project |> create_round() |> nothing_to_take()
    # Starting a new round ends the finished one before it.
    second = ctx.project |> create_round() |> nothing_to_take()
    assert Proposals.round(ctx.project, first.id).cancelled_at
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-parts[phx-value-round='#{second.id}']")

    # No element offers the ended round's part choices, so a hand-sent click stands in.
    render_hook(view, "compare_pick", %{"mode" => "parts", "round" => first.id})
    assert has_element?(view, "#flash-error", "not available for part choices")
    refute has_element?(view, "#mixed-take-tray")
    assert has_element?(view, "#comparison-parts[phx-value-round='#{second.id}']")
  end

  @tag spec: "agents.proposals.screens.end"
  test "closing a stopped round from Parts keeps the Talk tab and the selection", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    :ok = Proposals.stop(ctx.project, round.id)
    parent_cube(ctx.project)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#round-open-#{round.id}") |> render_click()
    select_parent_cube(view, ctx.project)
    # Parts offers part choices for open rounds only; the board keeps a stopped one's.
    refute has_element?(view, "#parts-compare-sources")

    view |> element("#multicam-end[data-label=Close]") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}?sel=cube&tab=objects")
    refute has_element?(view, "#multicam-end")
    assert has_element?(view, "#tab-objects[aria-selected=true]")
    assert has_element?(view, "#object-form-cube")
  end

  @tag spec: "agents.proposals.screens.end"
  test "Back to live comparison leaves a print view and returns the end control", ctx do
    round = create_round(ctx.project)
    proposal = ready(hd(round.proposals))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#print-button") |> render_click()
    view |> form("#print-source", source: "proposal-#{proposal.id}") |> render_change()
    assert has_element?(view, "#multicam-state[data-paused=true]")

    view |> element("#multicam-resume") |> render_click()
    assert has_element?(view, "#multicam-state[data-paused=false]")
    refute has_element?(view, "#multicam-resume")
    assert has_element?(view, "#multicam-end[data-label='End comparison']")
  end

  @tag spec: "agents.proposals.screens.end"
  test "a forged end or stop is refused while a pick is under way or on a picked round", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    [first | _] = round.proposals
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    # A pick may claim one proposal while another still runs.
    Repo.update!(Ecto.Changeset.change(Repo.reload!(first), state: :running))
    Repo.update!(Ecto.Changeset.change(Repo.reload!(round), pick_state: "picking"))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#multicam-end")
    # No element offers these events now, so the forged ones stand in for a hand-sent click.
    render_hook(view, "compare_end", %{"step" => "confirm"})
    render_hook(view, "compare_stop", %{})
    refute Proposals.round(ctx.project, round.id).cancelled_at
    assert Repo.reload!(first).state == :running

    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(round),
        pick_state: "picked",
        picked_proposal_id: first.id,
        picked_at: DateTime.utc_now()
      )
    )

    # The pick closes the board, so reopen the picked round from its row.
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#comparison-board")
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#multicam-end[data-label=Close]")
    render_hook(view, "compare_end", %{"step" => "confirm"})
    render_hook(view, "compare_stop", %{})
    refute Proposals.round(ctx.project, round.id).cancelled_at
  end

  @tag spec: "agents.proposals.screens.end"
  test "tabs that have not seen a pick start cannot end or stop the round", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    [first | _] = round.proposals
    {:ok, ending, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    Repo.update!(Ecto.Changeset.change(Repo.reload!(first), state: :running))
    {:ok, stopping, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(ending, "#comparison-end", "End comparison")
    assert has_element?(stopping, "#comparison-end", "Stop all")

    # No broadcast: neither tab has seen the pick start. The ending tab rereads
    # the round and keeps it in view, and stop/2 refuses the stopping tab.
    Repo.update!(Ecto.Changeset.change(Repo.reload!(round), pick_state: "picking"))
    ending |> element("#comparison-end") |> render_click()
    assert has_element?(ending, "#comparison-board")
    refute has_element?(ending, "#comparison-end")
    assert has_element?(ending, "#flash-info", "A pick is under way")
    stopping |> element("#comparison-end") |> render_click()
    refute Proposals.round(ctx.project, round.id).cancelled_at
    assert Repo.reload!(first).state == :running
  end

  @tag spec: "agents.proposals.screens.end"
  test "End comparison and stale confirms keep the round in view when a proposal restarted",
       ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    [first, second] = round.proposals
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-end", "End comparison")

    # 1. An answer in the proposal's own chat restarted it unseen by this tab.
    Repo.update!(Ecto.Changeset.change(Repo.reload!(first), state: :running))
    view |> element("#comparison-end") |> render_click()
    assert has_element?(view, "#comparison-end", "Stop all")
    assert has_element?(view, "#flash-info", "A proposal started again")
    refute Proposals.round(ctx.project, round.id).cancelled_at
    assert Repo.reload!(first).state == :running

    # 2. A stale compare_end click sent before the page showed Stop all stops nothing.
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    render_hook(view, "compare_end", %{})
    assert Repo.reload!(first).state == :running
    refute Proposals.round(ctx.project, round.id).cancelled_at
    assert has_element?(view, "#comparison-board")
    assert has_element?(view, "#comparison-end", "Stop all")

    # 3. Confirming an End comparison sheet that a restart closed stops nothing.
    ready(first)
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    view |> element("#comparison-end") |> render_click()
    assert has_element?(view, "#comparison-end-sheet[data-show=true]")

    Repo.update!(Ecto.Changeset.change(Repo.reload!(second), state: :running))
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    refute has_element?(view, "#comparison-end-sheet[data-show=true]")
    render_hook(view, "compare_end", %{"step" => "confirm"})

    assert Repo.reload!(second).state == :running
    refute Proposals.round(ctx.project, round.id).cancelled_at
    assert has_element?(view, "#comparison-board")
    assert has_element?(view, "#flash-info", "A proposal started again")
  end

  @tag spec: "agents.proposals.screens.end"
  test "an end is refused while a pick holds the round's lock", ctx do
    round = ctx.project |> create_round() |> nothing_to_take()
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    owner = self()

    # A pick holds this lock from its first read of the round until it records
    # picking, so an end in between would land on a round being picked.
    holder =
      start_supervised!(
        {Task,
         fn ->
           :global.trans({{Proposals, ctx.project.id}, self()}, fn ->
             send(owner, :pick_held)

             receive do
               :release -> :ok
             end
           end)
         end}
      )

    assert_receive :pick_held
    view |> element("#comparison-end") |> render_click()
    # The round stays open for the pick, in view, and the page says why.
    assert has_element?(view, "#comparison-board")
    assert has_element?(view, "#flash-info", "A pick is under way")
    refute Proposals.round(ctx.project, round.id).cancelled_at

    view |> element("#multicam-end") |> render_click()
    assert has_element?(view, "#comparison-board")
    refute Proposals.round(ctx.project, round.id).cancelled_at

    ref = Process.monitor(holder)
    send(holder, :release)
    assert_receive {:DOWN, ^ref, :process, ^holder, _}
    view |> element("#comparison-end") |> render_click()
    assert_patch(view, ~p"/p/#{ctx.project.id}")
    assert Proposals.round(ctx.project, round.id).cancelled_at
  end

  @tag spec: ["agents.proposals.screens.review", "agents.proposals.screens.pick"]
  test "closing a saved mixed Take leaves its verdict open to Pick a different one", ctx do
    round = create_round(ctx.project)
    Enum.each(round.proposals, &ready/1)

    # A partial or mixed Take records a verdict without a winner.
    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(round),
        picked_at: DateTime.utc_now(),
        pick_state: "picked",
        pick_data: %{"kind" => "mixed"}
      )
    )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(view, "#comparison-read-only")
    view |> element("#comparison-close") |> render_click()

    # Per-part Take refuses a cancelled round, so the close must not cancel it.
    assert is_nil(Repo.reload!(round).cancelled_at)
    view |> element("#round-open-#{round.id}") |> render_click()
    view |> element("#comparison-repick") |> render_click()
    assert has_element?(view, "#comparison-parts")
  end

  @tag spec: "agents.proposals.screens.review"
  test "a running proposal uses the chat's narration line", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    Repo.update!(Ecto.Changeset.change(proposal, state: :running))

    Chat.append(proposal.project, :turn_start, requests: [])

    Chat.append(proposal.project, :narration,
      text: "Sketching a hinged lid over six vial pockets"
    )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")

    assert has_element?(
             view,
             "#proposal-status-#{proposal.id} #turn-proposal-#{proposal.id}",
             "Sketching a hinged lid"
           )
  end

  @tag spec: "agents.proposals.screens.review"
  test "proposal jobs use names a person can read", _ctx do
    for {kind, label} <- [
          {"proposal_checks", "Checking the proposal"},
          {"proposal_pick", "Rendering the picked design"}
        ] do
      html =
        render_component(&ClayWeb.Project.Jobs.activity/1,
          jobs: [%{id: kind, kind: kind, status: :running, fraction: nil, stage: nil}]
        )

      node = html |> LazyHTML.from_fragment() |> LazyHTML.query("#job-#{kind}")
      assert LazyHTML.text(node) =~ label
    end
  end

  @tag spec: "agents.proposals.screens.review"
  test "a proposal's Tune picker keeps its selected part through a broadcast", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)

    objects =
      for id <- ~w(base lid) do
        File.write!(
          Path.join(proposal.project.dir, id <> ".scad"),
          "width = 10; // [1:1:20]\ncube(width);\n"
        )

        Clay.Scene.Object.from_map(%{
          "id" => id,
          "name" => String.capitalize(id),
          "role" => "part",
          "source" => %{"type" => "scad", "file" => id <> ".scad"}
        })
      end

    :ok = Scene.save(proposal.project, %Scene{objects: objects})
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#area-proposal-#{proposal.id}") |> render_click()
    view |> element("#tab-objects") |> render_click()
    view |> element("#tab-tune") |> render_click()
    view |> element("#tune-pick-lid") |> render_click()
    assert has_element?(view, "#tune-pick-lid[aria-checked=true]")
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(view)
    assert has_element?(view, "#tune-pick-lid[aria-checked=true]")
    send(view.pid, :comparison_tick)
    assert has_element?(view, "#tune-pick-lid[aria-checked=true]")
    assert has_element?(view, "#tune-read-only")
  end

  @tag spec: ["agents.proposals.screens.durable_pick", "agents.proposals_multicam.whole_take"]
  test "a reloaded failed pick shows its reason and offers another attempt", ctx do
    round = create_round(ctx.project)
    proposal = hd(round.proposals)
    ready(proposal)

    Repo.update!(
      Ecto.Changeset.change(round,
        pick_state: "failed",
        pick_error: "Main changed while picking. Check the lid and try again."
      )
    )

    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(view, "#comparison-pick-failed", "Main changed while picking")
    assert has_element?(view, "#comparison-pick-failed", "Choose a proposal below to try again")
    assert has_element?(view, "#proposal-pick-#{proposal.id}:not([disabled])")
    view |> element("#proposal-pick-#{proposal.id}") |> render_click()
    assert await_pick(ctx.project, round.id).picked_proposal_id == proposal.id
  end

  for mode <- [:undo, :history] do
    @tag spec: ["clay.history.restore_and_undo", "agents.proposals_multicam.whole_take"]
    @tag :openscad
    @tag restore_mode: mode
    @tag timeout: 180_000
    test "#{mode} finishes restoring Main after page closure during rendering", ctx do
      mode = ctx.restore_mode
      project = ctx.project
      source = "cube([10, 16, 8]);\n"
      File.write!(Path.join(project.dir, project.main), source)

      main = %{
        "id" => "main",
        "name" => "Restored Main",
        "role" => "part",
        "source" => %{"type" => "scad", "file" => project.main}
      }

      :ok = Scene.save(project, Scene.from_map(%{"objects" => [main]}))
      baseline = File.read!(Project.path(project, "scene.json"))
      assert {:ok, before} = History.checkpoint(project, "Main", "user")

      round = undo_round(project, mode)

      {:ok, view, _} = live(ctx.conn, ~p"/p/#{project.id}")

      case round do
        %{proposals: proposals, id: round_id} ->
          proposal = Enum.find(proposals, &(&1.backend == "codex"))
          view |> element("#proposal-pick-#{proposal.id}") |> render_click()
          picked = await_pick(project, round_id)
          assert picked.before_revision == before["n"]
          assert_receive {:job, %{kind: "proposal_pick", id: job_id}}, 30_000
          assert_enqueued(worker: Clay.Jobs.Worker, args: %{"id" => job_id})
          assert %{failure: 0} = Oban.drain_queue(queue: :pipeline)
          render(view)
          assert has_element?(view, "#toast-undo")

        nil ->
          File.write!(Path.join(project.dir, project.main), "cube(20);\n")
          assert {:ok, _} = History.checkpoint(project, "Winner", "user")
          assert {:ok, _} = Assembly.render(project, views: false)
      end

      History.settle()
      winner = Assembly.manifest(project)
      assert hd(winner["objects"])["bbox"]["size"] == [20.0, 20.0, 20.0]
      Chat.subscribe(project.id)
      holder = hold_main(project, :render)
      flush_project_changes()

      if round do
        view |> element("#toast-undo") |> render_click()
      else
        view |> element("#menu-history") |> render_click()
        render_async(view)
        view |> element("#revision-#{before["n"]} [phx-click=history_pick]") |> render_click()
        view |> element("#history-restore") |> render_click()
      end

      assert_receive {:project, :changed}, 30_000
      assert File.read!(Project.path(project, "scene.json")) == baseline
      assert File.read!(Path.join(project.dir, project.main)) == source
      assert Assembly.manifest(project) == winner
      GenServer.stop(view.pid)
      {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{project.id}")
      send(holder, :release)

      assert_receive {:viewer, :scene,
                      %{"objects" => [%{"bbox" => %{"size" => [10.0, 16.0, 8.0]}}]}},
                     30_000

      assert :ok = Assembly.while_idle(project, fn -> :ok end)
      restored = Assembly.manifest(project)
      assert hd(restored["objects"])["bbox"]["size"] == [10.0, 16.0, 8.0]
      render(reloaded)

      assert_push_event(reloaded, "viewer:scene", %{
        "objects" => [%{"bbox" => %{"size" => [10.0, 16.0, 8.0]}}]
      })

      GenServer.stop(reloaded.pid)
      {:ok, fresh, _} = live(ctx.conn, ~p"/p/#{project.id}")
      url = Assembly.manifest_url(project, restored)
      assert has_element?(fresh, "#viewer[data-scene-url='#{url}']")
      fresh |> element("#tab-objects") |> render_click()
      assert has_element?(fresh, "#row-main", "Restored Main")
      assert File.read!(Project.path(project, "scene.json")) == baseline
      assert File.read!(Path.join(project.dir, project.main)) == source

      if round do
        assert Projects.get!(project.id).agent_backend == "codex"
        assert Proposals.round(project, round.id).pick_state == "picked"
        assert has_element?(fresh, "#round-verdict-#{round.id}", "Pick undone")
        refute has_element?(fresh, "#round-undo-#{round.id}")
      end
    end
  end

  @tag spec: [
         "agents.proposals.screens.durable_pick",
         "agents.proposals_multicam.whole_take",
         "agents.proposals_multicam.tile_outcome"
       ]
  @tag timeout: 180_000
  test "a pick survives page closure, Undo uses the Before revision, and the verdict can change",
       ctx do
    round = create_round(ctx.project)
    for proposal <- round.proposals, do: ready(proposal)
    first = Enum.find(round.proposals, &(&1.backend == "codex"))
    second = Enum.find(round.proposals, &(&1.backend == "claude"))
    Chat.subscribe(ctx.project.id)
    holder = hold_main(ctx.project, :history)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    view |> element("#proposal-pick-#{first.id}") |> render_click()
    assert has_element?(view, "#comparison-pick-working", "Picking")
    GenServer.stop(view.pid)
    {:ok, reloaded, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    # The count reads Picking…, and the notice under it does not say it again.
    assert has_element?(reloaded, "#comparison-progress", "Picking…")
    assert has_element?(reloaded, "#comparison-picking", "keeps going if you reload")
    refute has_element?(reloaded, "#comparison-picking", "Picking")
    send(holder, :release)
    picked = await_pick(ctx.project, round.id)
    after_revision = hd(History.list(ctx.project))["n"]
    assert length(History.list(ctx.project)) == 2
    File.write!(Path.join(ctx.project.dir, "unrelated.scad"), "// later note")
    assert {:ok, _} = History.checkpoint(ctx.project, "Later unrelated edit", "user")
    assert is_integer(picked.before_revision)
    Chat.broadcast(ctx.project.id, {:round, round.id})
    render(reloaded)
    assert_push_event(reloaded, "multicam:taken", %{round_id: taken_id})
    assert taken_id == round.id
    assert has_element?(reloaded, "#round-verdict-#{round.id}", "You picked Codex")
    assert has_element?(reloaded, "#toast-undo[phx-value-n='#{picked.before_revision}']")
    assert hd(History.list(ctx.project))["n"] != picked.before_revision
    reloaded |> element("#toast-undo") |> render_click()
    render_async(reloaded, 30_000)
    assert Scene.load(ctx.project).objects == []
    assert Projects.get!(ctx.project.id).agent_backend == "codex"
    assert Proposals.round(ctx.project, round.id).pick_state == "picked"
    assert has_element?(reloaded, "#round-verdict-#{round.id}", "Pick undone")
    refute has_element?(reloaded, "#round-undo-#{round.id}")
    GenServer.stop(reloaded.pid)
    File.rm!(Project.path(ctx.project, "history/restored.json"))
    {:ok, after_undo, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    assert has_element?(after_undo, "#round-verdict-#{round.id}", "Pick undone")
    refute has_element?(after_undo, "#round-undo-#{round.id}")
    assert {:ok, _} = History.restore(ctx.project, after_revision)
    render(after_undo)
    assert has_element?(after_undo, "#round-verdict-#{round.id}", "You picked Codex")
    assert has_element?(after_undo, "#round-undo-#{round.id}")
    assert {:ok, _} = History.restore(ctx.project, picked.before_revision)
    render(after_undo)
    assert has_element?(after_undo, "#round-verdict-#{round.id}", "Pick undone")
    after_undo |> element("#round-open-#{round.id}") |> render_click()
    assert has_element?(after_undo, "#comparison-read-only", "Pick undone")
    refute has_element?(after_undo, "#comparison-undo")
    # The stage agrees: the undone pick's tile gives the closed round's reason.
    assert %{"take" => false, "label" => label, "reason" => reason} =
             tile(multicam_payload(after_undo), first).outcome

    refute label == "Picked"
    assert reason == Outcome.closed(Proposals.round(ctx.project, round.id))
    after_undo |> element("#round-repick-#{round.id}") |> render_click()
    after_undo |> element("#proposal-pick-#{second.id}") |> render_click()
    picked_again = await_pick(ctx.project, round.id)
    assert picked_again.picked_proposal_id == second.id
  end

  @tag spec: ["agents.proposals.screens.start", "agents.proposals_multicam.start"]
  test "tiles show Clay's setup steps while a round is starting and preparing", ctx do
    holder = hold_main(ctx.project, :render)
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    render_hook(view, "compare_request", %{"text" => "A small case"})
    params = %{"request" => "A small case", "lineup" => form_lineup()}
    view |> form("#compare-form", params) |> render_submit()

    # Before Proposals.start returns, seeded setup tiles are already on the stage.
    setup_payload = multicam_payload(view)
    assert String.starts_with?(setup_payload["id"], "starting:")
    assert length(setup_payload["contenders"]) == 2

    assert Enum.all?(setup_payload["contenders"], fn c ->
             c["outcome"]["label"] == "Saving Main" and c["outcome"]["setup"] == true
           end)

    send(holder, :release)
    render_async(view, 30_000)

    # Once persisted, the real round takes over showing "Preparing the design"
    # before startup renders finish.
    live_payload = multicam_payload(view)
    refute String.starts_with?(live_payload["id"], "starting:")
    assert length(live_payload["contenders"]) == 2

    assert Enum.all?(live_payload["contenders"], fn c ->
             c["outcome"]["label"] in [
               "Preparing the design",
               "Starting Claude",
               "Starting Codex",
               "Working"
             ]
           end)
  end

  defp undo_round(project, :undo) do
    round = create_round(project)
    for proposal <- round.proposals, do: ready(proposal)
    round
  end

  defp undo_round(_project, :history), do: nil
end
