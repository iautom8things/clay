defmodule ClayWeb.StudioRoundTest do
  # shared: application config workspace is global, and two tests suspend Cues and Proposals.Queue
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  @moduletag :openscad
  import Phoenix.LiveViewTest
  alias Clay.{Chat, History, Projects, Proposals, Repo}
  alias Clay.Proposals.{Proposal, Round}
  alias Clay.Studio.Cues
  alias Clay.Workpad.Drafts

  setup :register_and_log_in_local_owner
  @moduletag :tmp_dir
  setup %{tmp_dir: tmp, scope: scope} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      History.settle()
      Application.put_env(:clay, :workspace, previous)
    end)

    {:ok, parent} = Projects.create(scope, "Round parent")
    round = Clay.ProposalFixtures.round!(parent, "Build independently", ["claude", "claude"])

    forks =
      for proposal <- round.proposals do
        fork = proposal.project

        proposal
        |> Ecto.Changeset.change(
          state: :running,
          metrics:
            Map.put(proposal.metrics, "started_at", DateTime.to_iso8601(DateTime.utc_now()))
        )
        |> Repo.update!()

        File.mkdir_p!(Clay.Project.path(fork, "out"))

        File.write!(
          Clay.Project.path(fork, "out/scene.json"),
          Jason.encode!(%{objects: [], negatives: [], collisions: []})
        )

        fork
      end

    %{project: parent, round: round, forks: forks}
  end

  defp part_page(view) do
    assert_push_event(view, "studio:cues", page, 5000)

    case Enum.find(page.cues, &(&1.kind == :part_completed)) do
      nil ->
        render_hook(view, "studio_ack", %{turn_id: page.turn_id, through_seq: page.through_seq})
        part_page(view)

      part ->
        {page, part}
    end
  end

  @tag :openscad
  @tag spec: ["agents.proposals_multicam.copy_checks", "clay.studio_cues.owner_bridge"]
  test "the routed parent receives a working contender draft before Main changes and closes subscriptions",
       ctx do
    [fork | _] = ctx.forks
    {:ok, draft} = Drafts.open(fork, "Working lid")
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, fork.id}, "fork-turn")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    before = File.read!(Path.join(fork.dir, fork.main))
    context = Clay.Workpad.studio_context(Drafts.project(fork, draft))
    assert context.feed_id == "draft:" <> draft["id"]
    draft_project = Drafts.project(fork, draft)

    object =
      Clay.Scene.Object.with_defaults(%Clay.Scene.Object{
        id: "lid",
        name: "Lid",
        role: "part",
        source: %{"type" => "primitive", "shape" => "box", "size" => [12, 10, 2]}
      })

    assert :ok = Clay.Scene.save(draft_project, %Clay.Scene{objects: [object]})
    assert {:ok, _} = Clay.Assembly.render(draft_project, views: false)
    {page, part} = part_page(view)
    assert page.project_id == fork.id
    assert page.contender_id == fork.id
    assert part.feed_id == "draft:" <> draft["id"]
    bytes = File.read!(Clay.Assembly.stl_path(draft_project, "lid"))
    assert part.result["h"] == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    seq = page.through_seq
    actor = %Clay.MCP.LocalActor{tenant_id: fork.tenant_id, project_id: fork.id}

    assert %{isError: false} =
             Clay.MCP.Tools.call(
               "look",
               %{"draft" => draft["id"], "views" => ["iso"]},
               fork.id,
               actor
             )

    render(view)
    proposal = Repo.get_by!(Proposal, project_id: fork.id)
    assert has_element?(view, "#proposal-#{proposal.id} img")
    assert File.read!(Path.join(fork.dir, fork.main)) == before
    render_hook(view, "studio_ack", %{turn_id: "fork-turn", through_seq: seq})
    render_click(element(view, "#comparison-close"))
    assert :sys.get_state(view.pid).socket.assigns.contender_subscriptions == %{}
  end

  @tag spec: ["clay.studio_cues.bounded", "clay.studio_cues.owner_bridge"]
  test "a busy journal queues one acknowledgement for each contender page", ctx do
    [fork | _] = ctx.forks
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    owner = view.pid

    for seq <- 1..2 do
      assert {:ok, %{seq: ^seq}} =
               Cues.publish(ctx.scope, fork.id, %{
                 turn_id: "fork-ack",
                 feed_id: "main",
                 generation: 1,
                 kind: :part_completed,
                 targets: ["base"],
                 result: %{h: "mesh-#{seq}"}
               })

      assert_push_event(view, "studio:cues", %{turn_id: "fork-ack", through_seq: ^seq}, 2000)
      :ok = :sys.suspend(Cues)

      try do
        for _ <- 1..20 do
          render_hook(view, "studio_ack", %{turn_id: "fork-ack", through_seq: seq})
        end

        {:messages, messages} = Process.info(Process.whereis(Cues), :messages)

        assert Enum.count(messages, fn
                 {:"$gen_cast", {:ack, ^owner, _, "fork-ack", ^seq}} -> true
                 _ -> false
               end) == 1
      after
        :sys.resume(Cues)
      end
    end
  end

  @tag spec: [
         "agents.proposals_multicam.copy_checks",
         "agents.proposals_multicam.metrics",
         "agents.proposals.screens.review"
       ]
  test "activity, working pictures, narration, questions and usage update without chat-history reads or polling",
       ctx do
    [fork | _] = ctx.forks
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    parent = self()
    handler = "round-queries-#{Ecto.UUID.generate()}"

    :telemetry.attach(
      handler,
      [:clay, :repo, :query],
      fn _, _, meta, _ ->
        if String.contains?(meta.query, "chat_events"), do: send(parent, :chat_history_query)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    File.mkdir_p!(Clay.Project.path(fork, "workpad"))
    File.write!(Clay.Project.path(fork, "workpad/lid.png"), "image")
    Proposals.progress(fork, :activity, %{"phase" => "thinking", "turn_id" => "working"})
    Proposals.progress(fork, :chat, %{"kind" => "narration", "text" => "Shaping the lid"})

    Proposals.progress(fork, :chat, %{
      "kind" => "pad_item",
      "area_id" => "draft",
      "pictures" => [".clay/workpad/lid.png"]
    })

    Proposals.progress(fork, :chat, %{"kind" => "question", "text" => "Which lid?"})

    Proposals.live_usage(fork, %{
      "ordinary_input" => 2,
      "cache_write" => 0,
      "cache_read" => 0,
      "output" => 3,
      "payer" => "plan",
      "plan" => %{"label" => "Claude plan"},
      "pricing_basis" => "reported"
    })

    # A call into the same LiveView mailbox drains all preceding PubSub events.
    render(view)
    proposal = Repo.get_by!(Proposal, project_id: fork.id)
    assert text(view, "#proposal-status-#{proposal.id} .k-activity-what") == "Shaping the lid"
    assert text(view, "#proposal-question-#{proposal.id}") == "Which lid?"
    assert has_element?(view, "#proposal-#{proposal.id} img[src*='lid.png']")
    assert has_element?(view, "#proposal-usage-#{proposal.id}", "5")
    assert has_element?(view, "#proposal-usage-#{proposal.id}", "Claude plan")
    assert proposal.metrics["tokens"] == 5
    assert proposal.metrics["payer"] == "plan"
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.comparison_timer == nil
    refute_received :chat_history_query
    refute Enum.any?(elem(Process.info(view.pid, :messages), 1), &(&1 == :comparison_tick))
  end

  @tag spec: "clay.studio_cues.owner_bridge"
  test "a proposal drops its pending parent lifecycle subscription when ownership changes", ctx do
    [fork | _] = ctx.forks
    Repo.update!(Ecto.Changeset.change(ctx.round, pick_state: "picking"))
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{fork.id}")
    assert :sys.get_state(view.pid).socket.assigns.comparison_parent_subscription == ctx.round.id

    other = Clay.Accounts.Scope.for_user(Clay.AccountsFixtures.user_fixture())

    Repo.get!(Clay.Projects.Record, ctx.project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Repo.update!()

    Repo.update!(
      Ecto.Changeset.change(ctx.round, pick_state: "failed", pick_error: "Private error")
    )

    Phoenix.PubSub.broadcast(
      Clay.PubSub,
      Proposals.lifecycle_topic(ctx.round.id),
      {:proposal_round, ctx.project.id, ctx.round.id}
    )

    render(view)
    assert :sys.get_state(view.pid).socket.assigns.comparison_parent_subscription == nil
    refute has_element?(view, "#flash-error", "Private error")
  end

  @tag spec: [
         "agents.proposals.screens.review",
         "clay.studio_composition.feature_ownership",
         "clay.agent_runtime.stopping_feedback"
       ]
  test "a card mounted mid-turn renders new narration and starts fresh on a follow-up", ctx do
    [fork | _] = ctx.forks
    first = Chat.append(fork, :turn_start, requests: [])
    Chat.append(fork, :narration, text: "Old caption")
    {:ok, view, _} = live(ctx.conn, ~p"/p/#{ctx.project.id}")
    proposal = Repo.get_by!(Proposal, project_id: fork.id)
    status = "#proposal-status-#{proposal.id}"
    assert has_element?(view, status, "Old caption")

    Chat.append(fork, :narration, text: "New caption")
    render(view)
    assert has_element?(view, status <> " .k-activity-what", "New caption")
    refute has_element?(view, status <> " .k-activity-what", "Old caption")

    Chat.append(fork, :tool, name: "Bash", summary: "check the lid")
    Chat.append(fork, :turn_end, turn_id: first["id"])
    render(view)
    assert has_element?(view, status, "Worked for")

    assert has_element?(view, status <> " [data-working=false]")

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(status <> " .kc-rawlog-name")
           |> LazyHTML.to_tree()
           |> length() == 1

    assert text(view, status <> " .kc-rawlog-name") == "Bash"

    Chat.append(fork, :user, text: "Make the lid taller")
    second = Chat.append(fork, :turn_start, requests: [])
    Chat.append(fork, :tool, name: "Bash", summary: "check the taller lid")
    render(view)
    assert has_element?(view, status, "Running a check")
    refute has_element?(view, status, "New caption")

    Chat.append(fork, :narration, text: "Shaping the taller lid")
    # A late completion from the preceding turn must not close the follow-up.
    Chat.append(fork, :turn_end, turn_id: first["id"])
    render(view)
    assert has_element?(view, status, "Shaping the taller lid")

    assert has_element?(view, status <> " [data-cue-turn='#{second["id"]}'][data-working=true]")

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(status <> " .kc-rawlog-name")
           |> LazyHTML.to_tree()
           |> length() == 1

    assert text(view, status <> " .kc-rawlog-name") == "Bash"
  end

  @tag spec: "clay.studio_cues.owner_bridge"
  test "fork delivery rechecks ownership with an unacknowledged page", ctx do
    [fork | _] = ctx.forks
    {:ok, ref} = Cues.subscribe(ctx.scope, fork.id)

    assert {:ok, _} =
             Cues.publish(ctx.scope, fork.id, %{
               turn_id: "private",
               feed_id: "main",
               generation: 1,
               kind: :phase,
               targets: [],
               result: %{phase: "thinking"}
             })

    assert_receive {:studio_cues, ^ref, _}, 2000
    other = Clay.Accounts.Scope.for_user(Clay.AccountsFixtures.user_fixture())

    Repo.get!(Clay.Projects.Record, ctx.project.id)
    |> Ecto.Changeset.change(tenant_id: other.tenant_id)
    |> Repo.update!()

    assert_receive {:studio_cues_closed, ^ref}, 2000
    assert {:error, :forbidden} = Cues.subscribe(ctx.scope, fork.id)
    assert {:error, :forbidden} = Cues.subscribe(other, fork.id)
  end

  @tag spec: ["clay.studio_cues.usage", "agents.proposals_multicam.metrics"]
  test "usage cadence preserves reports and only emits at five second boundaries", ctx do
    [fork | _] = ctx.forks
    {:ok, _} = Registry.register(Clay.AgentRegistry, {:studio_turn, fork.id}, "usage-turn")
    {:ok, ref} = Cues.subscribe(ctx.scope, fork.id)

    usage = %{
      "ordinary_input" => 1,
      "cache_write" => 0,
      "cache_read" => 0,
      "output" => 2,
      "payer" => "plan",
      "plan" => %{"window" => "weekly", "used_percent" => 4},
      "pricing_basis" => "CLI source"
    }

    assert Proposals.emit_usage(fork, usage, nil, 0) == 0
    assert Proposals.emit_usage(fork, usage, 0, 4999) == 0
    assert Proposals.emit_usage(fork, usage, 0, 5000) == 5000
    assert_receive {:studio_cues, ^ref, page}, 2000

    cues =
      if length(page.cues) == 1 do
        assert :ok = Cues.ack(ref, page.turn_id, page.through_seq)
        assert_receive {:studio_cues, ^ref, next}, 2000
        page.cues ++ next.cues
      else
        page.cues
      end

    assert length(cues) == 2
    assert Enum.all?(cues, &(&1.kind == :usage and &1.result == usage))
    assert :ok = Cues.unsubscribe(ref)
  end

  @tag spec: ["agents.proposals_multicam.copy_checks", "agents.proposals.metrics"]
  test "copy checks discard older generations and changed input hashes", ctx do
    [fork | _] = ctx.forks
    proposal = Repo.get_by!(Proposal, project_id: fork.id)
    {:ok, hashes} = Clay.Workpad.Drafts.Copy.project_hashes(fork)
    # The production completion hook registers each successful copy.
    actor = %Clay.MCP.LocalActor{tenant_id: fork.tenant_id, project_id: fork.id}
    # Queue starts a check 300 ms after a copy unless another copy replaces it. A
    # loaded run can spend longer than that between the copies below and start an
    # extra check. Holding Queue until the last copy has landed leaves one check.
    # Nothing before the resume may call Queue or mount a LiveView.
    :ok = :sys.suspend(Proposals.Queue)
    on_exit(fn -> :sys.resume(Proposals.Queue) end)

    assert :ok =
             Clay.MCP.DraftCalls.completed("copy_objects", %{"to" => "main"}, fork, actor, %{
               isError: false
             })

    first = Repo.get!(Proposal, proposal.id).metrics["copy_generation"]
    Proposals.copied(fork)
    latest = Repo.get!(Proposal, proposal.id).metrics["copy_generation"]
    refute first == latest
    assert :ok = Proposals.check_copy(fork, first)
    refute Enum.any?(Clay.Jobs.list(fork.id), &(&1.kind == "proposal_copy_checks"))
    Proposals.copy_checked(proposal.id, first, hashes, %{"fit" => "stale"})
    assert Repo.get!(Proposal, proposal.id).metrics["copy_checks"] == nil
    File.write!(Path.join(fork.dir, fork.main), "cube(25);\n")
    Proposals.copy_checked(proposal.id, latest, hashes, %{"fit" => "wrong bytes"})
    assert Repo.get!(Proposal, proposal.id).metrics["copy_checks"] == nil
    {:ok, current} = Clay.Workpad.Drafts.Copy.project_hashes(fork)
    Proposals.copy_checked(proposal.id, latest, current, %{"fit" => nil, "mechanics" => nil})

    assert Repo.get!(Proposal, proposal.id).metrics["copy_checks"] == %{
             "fit" => nil,
             "mechanics" => nil
           }

    Chat.subscribe(fork.id)
    Proposals.copied(fork)
    Proposals.copied(fork)
    :ok = :sys.resume(Proposals.Queue)
    assert_receive {:job, %{kind: "proposal_copy_checks", id: job_id}}, 2000
    records = Clay.Jobs.list(fork.id)
    assert Enum.count(records, &(&1.kind == "proposal_copy_checks")) == 1
    on_exit(fn -> Clay.Jobs.take_callback(job_id) end)

    Proposals.schedule_checks(%{
      Repo.get!(Proposal, proposal.id)
      | metrics: %{
          "changed" => ["lid"],
          "started_at" => "running"
        }
    })

    refute Enum.any?(Clay.Jobs.list(fork.id), &(&1.kind == "proposal_checks"))
  end

  @tag spec: "clay.studio_cues.owner_bridge"
  test "closing a round removes the parent's subscription but keeps the fork's own feed readable",
       ctx do
    [fork | _] = ctx.forks
    {:ok, parent_ref} = Cues.subscribe(ctx.scope, fork.id, parent_id: ctx.project.id)
    {:ok, direct_ref} = Cues.subscribe(ctx.scope, fork.id)

    Repo.get!(Round, ctx.round.id)
    |> Ecto.Changeset.change(cancelled_at: DateTime.utc_now())
    |> Repo.update!()

    assert_receive {:studio_cues_closed, ^parent_ref}, 2000

    assert {:ok, _} =
             Cues.publish(ctx.scope, fork.id, %{
               turn_id: "later",
               feed_id: "main",
               generation: 1,
               kind: :phase,
               targets: [],
               result: %{phase: "thinking"}
             })

    assert_receive {:studio_cues, ^direct_ref, _}, 2000
    assert :ok = Cues.unsubscribe(direct_ref)
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end
end
