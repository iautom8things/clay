defmodule Clay.Proposals.OutcomeTest do
  # shared: application config hosted is global
  use Clay.TestCase, async: false
  use ExUnitProperties
  @moduletag area: :history
  @moduletag spec: "agents.proposals_multicam.tile_outcome"

  alias Clay.Project
  alias Clay.Proposals.{Outcome, Proposal, Round}

  @parts ~w(bell_50_bottom bell_50_top bell_60_bottom bell_60_top bell_70_bottom
            bell_70_top cage_bottom cage_top hammered_bottom hammered_top)

  defp proposal(state, metrics, failure \\ nil) do
    %Proposal{
      id: "p",
      state: state,
      failure: failure,
      project: %Project{id: "fork", slug: "fork", dir: "/nonexistent/fork"},
      metrics: Map.merge(%{"parts" => 11, "uncopied" => []}, metrics)
    }
  end

  test "the incident's Codex contender needs an answer and has nothing to take" do
    codex = proposal(:done, %{"changed" => [], "has_question" => true})
    question = %{"text" => "The draft copy stalled. How should I proceed?"}

    assert %{label: "Needs your answer", take?: false, tone: "warn", reason: reason} =
             Outcome.of(codex, question?: Outcome.asked?(codex, question))

    assert reason == "It asked a question. No change to your design."
  end

  test "the incident's Antigravity contender collides with Main and names the parts" do
    antigravity =
      proposal(:failed, %{"changed" => @parts}, "The agent turn ran out of time after 1 h.")

    assert %{label: "Ran out of time", take?: true, reason: "10 parts are ready to take"} =
             Outcome.of(antigravity)

    assert %{label: "Collides with Main", take?: false, reason: reason} =
             Outcome.of(antigravity, collisions: @parts)

    assert reason ==
             "Main changed bell_50_bottom and 9 more since this comparison started. " <>
               "Choose sources by part to replace Main's version."

    # The person knows a part by its name, as the Take tray shows it.
    names = %{"bell_50_bottom" => "Bell bottom"}

    assert %{reason: "Main changed Bell bottom and 9 more since" <> _} =
             Outcome.of(antigravity, collisions: @parts, names: names)
  end

  # Part ids are lowercase, and an agent acts on one as it reads it, so the
  # sentence starts with Main and names each part as given.
  test "a collision sentence names the part as given, id or name" do
    assert Outcome.collision(["bell_50_bottom"]) ==
             "Main changed bell_50_bottom since this comparison started"

    assert Outcome.collision(["ball", "star"], %{"ball" => "ball 12 mm"}) ==
             "Main changed ball 12 mm and 1 more since this comparison started"

    assert Outcome.collision(["cube"], %{"cube" => "Small cube"}) ==
             "Main changed Small cube since this comparison started"
  end

  test "a finished proposal with changes is ready and counts its parts" do
    assert %{label: "Ready", take?: true, tone: "pass", reason: "1 part is ready to take"} =
             Outcome.of(proposal(:done, %{"changed" => ["cube"]}))

    assert %{label: "Stopped", take?: true, reason: "2 parts are ready to take"} =
             Outcome.of(proposal(:stopped, %{"changed" => ["a", "b"]}))

    assert %{label: "Could not finish", take?: true} =
             Outcome.of(proposal(:failed, %{"changed" => ["a"]}, "The agent crashed."))
  end

  # A turn measured before has_question meant "unanswered" recorded every
  # question it asked. Round f5566767's Codex contender is one.
  test "an answered question needs no answer, whatever the turn recorded" do
    question = %{"text" => "Which lid?"}

    for state <- [:done, :stopped, :failed] do
      recorded = proposal(state, %{"changed" => ["cube"], "has_question" => true})
      refute Outcome.asked?(recorded, nil)
      assert Outcome.asked?(recorded, question)

      unrecorded = proposal(state, %{"changed" => ["cube"], "has_question" => false})
      assert Outcome.asked?(unrecorded, question)
    end

    stale = proposal(:done, %{"changed" => ["cube"], "has_question" => true})
    assert %{label: "Ready", take?: true} = Outcome.of(stale)
    assert %{label: "Ready"} = Outcome.of(stale, question?: Outcome.asked?(stale, nil))
  end

  test "a working proposal waits on no answer, even with a question in its chat" do
    for state <- [:queued, :running] do
      refute Outcome.asked?(proposal(state, %{}), %{"text" => "Which lid?"})
    end
  end

  test "an open question wins over Ready and keeps Take open when parts are ready" do
    ready = proposal(:done, %{"changed" => ["cube"]})

    assert %{label: "Needs your answer", take?: true, reason: reason} =
             Outcome.of(ready, question?: true)

    assert reason == "It asked a question. 1 part is ready to take."

    assert %{label: "Needs your answer", take?: false, reason: collides} =
             Outcome.of(ready, question?: true, collisions: ["cube"])

    assert collides ==
             "It asked a question. Main changed cube since this comparison started."
  end

  test "nothing to take names why" do
    assert %{label: "Nothing to take", take?: false, reason: "No change to your design"} =
             Outcome.of(proposal(:done, %{"changed" => false}))

    assert %{label: "Stopped", take?: true, reason: "Draft ready to take: Latch study"} =
             Outcome.of(proposal(:stopped, %{"changed" => [], "uncopied" => ["Latch study"]}))

    previous = Application.fetch_env(:clay, :hosted)
    on_exit(fn -> Clay.FakeAgentCLI.restore_env([{:hosted, previous}]) end)
    Application.put_env(:clay, :hosted, true)

    assert %{label: "Only in a draft", take?: false, reason: "Only in a draft: Latch study"} =
             Outcome.of(proposal(:stopped, %{"changed" => [], "uncopied" => ["Latch study"]}))

    Clay.FakeAgentCLI.restore_env([{:hosted, previous}])

    assert %{label: "Nothing to take", reason: "Changes in Main not confirmed yet"} =
             Outcome.of(proposal(:done, %{"changed" => nil}))

    assert %{label: "Nothing to take", reason: "No finished parts in this proposal's Main yet"} =
             Outcome.of(proposal(:done, %{"changed" => ["cube"]}), parts: 0)

    assert %{
             label: "Could not finish",
             take?: false,
             tone: "fail",
             reason: "The agent crashed. No change to your design."
           } = Outcome.of(proposal(:failed, %{"changed" => []}, "The agent crashed."))

    assert %{
             label: "Nothing to take",
             take?: false,
             tone: "warn",
             reason: "Cancelled by user. No change to your design."
           } = Outcome.of(proposal(:stopped, %{"changed" => []}, "Cancelled by user."))
  end

  @tag spec: "agents.proposals_multicam.tile_outcome"
  test "zero-edit fork of a project with an implicit reference scan reports zero changed parts" do
    root =
      Path.join(System.tmp_dir!(), "clay-outcome-ref-#{System.unique_integer([:positive])}")

    parent_dir = Path.join(root, "parent")
    fork_dir = Path.join(root, "fork")
    on_exit(fn -> File.rm_rf(root) end)

    File.mkdir_p!(Path.join(parent_dir, ".clay"))
    File.mkdir_p!(Path.join(fork_dir, ".clay"))
    File.write!(Path.join(parent_dir, "clip_box.scad"), "cube([50, 35, 20]);\n")
    File.write!(Path.join(parent_dir, ".clay/reference.stl"), "solid ref\nendsolid ref\n")

    parent = %Project{
      id: "parent-id",
      slug: "clip_box",
      title: "Clip Box",
      main: "clip_box.scad",
      dir: parent_dir
    }

    assert {:ok, _} =
             Clay.Scene.add_objects(parent, [
               %{
                 "id" => "clip_box",
                 "name" => "Cable Clip Box",
                 "role" => "part",
                 "source" => %{"type" => "scad", "file" => "clip_box.scad"}
               }
             ])

    {:ok, baseline} = Clay.Workpad.Drafts.Copy.project_hashes(parent)
    :ok = Clay.Proposals.Files.clone(parent, fork_dir, [])

    fork = %{
      parent
      | id: "fork-id",
        parent_id: parent.id,
        slug: "clip_box__proposal_a",
        dir: fork_dir
    }

    changes = Clay.Proposals.Metrics.changes(fork, baseline)

    assert changes["changed"] == []

    for state <- [:failed, :stopped] do
      out = Outcome.of(proposal(state, Map.merge(changes, %{"parts" => 1})))
      refute out.take?
      refute out.reason =~ "1 part is ready to take"
    end
  end

  test "a working proposal keeps Take closed with a reason" do
    for {state, label} <- [running: "Working", queued: "Waiting for an agent slot"] do
      assert %{label: ^label, take?: false, reason: "Take opens when it finishes"} =
               Outcome.of(proposal(state, %{"changed" => ["cube"], "has_question" => true}))
    end
  end

  test "queued proposals show Clay's setup steps before falling back to waiting for an agent slot" do
    for {step, backend, expected} <- [
          {"saving", "claude", "Saving Main"},
          {"copying", "codex", "Copying the design"},
          {"preparing", "claude", "Preparing the design"},
          {"starting", "claude", "Starting Claude"},
          {"starting", "codex", "Starting Codex"},
          {"starting", "antigravity", "Starting Antigravity"},
          {nil, "claude", "Waiting for an agent slot"}
        ] do
      p = %{proposal(:queued, %{"setup" => step}) | backend: backend}

      assert %{
               label: ^expected,
               take?: false,
               tone: "neutral",
               reason: "Take opens when it finishes"
             } =
               Outcome.of(p)
    end
  end

  @at ~U[2026-11-18 10:00:00Z]
  @picked [picked_at: @at, pick_state: "picked"]

  # Each round state, whether the person chose Pick a different one, and why
  # Take is closed (nil when it is open).
  @rounds [
    {"open", [], false, nil},
    {"running", [proposals: [%Proposal{state: :running}]], false, nil},
    {"picking", [pick_state: "picking"], false, "A pick is in progress"},
    {"picked", @picked, false, "Already picked. Pick a different one from the comparison."},
    {"repick", @picked, true, nil},
    {"repick while picking", [picked_at: @at, pick_state: "picking"], true,
     "A pick is in progress"},
    {"cancelled", [cancelled_at: @at], false, nil},
    {"swept", [swept_at: @at], false, "This comparison is saved"},
    {"swept after a pick", @picked ++ [swept_at: @at], true, "This comparison is saved"}
  ]

  @tag spec: ["agents.proposals_multicam.tile_outcome", "agents.proposals.screens.review"]
  test "one rule says when a round's Take is closed and why" do
    Enum.each(@rounds, fn {state, fields, repick, reason} ->
      round = struct!(Round, Keyword.put_new(fields, :proposals, []))
      assert Outcome.closed(round, repick) == reason, state
    end)

    # Without a repick, a recorded pick closes Take.
    assert Outcome.closed(struct!(Round, @picked)) =~ "Already picked"
  end

  # Seen on round b9888939's tile: "... since this comparison started. Choose
  # sources by part to replace Main's version", the second sentence cut short.
  test "every reason of two sentences ends in a period" do
    ready = proposal(:done, %{"changed" => ["cube"]})
    unchanged = proposal(:done, %{"changed" => []})

    reasons = [
      Outcome.of(ready, question?: true).reason,
      Outcome.of(unchanged, question?: true).reason,
      Outcome.of(ready, question?: true, collisions: ["cube"]).reason,
      Outcome.of(ready, collisions: ["cube"]).reason,
      Outcome.of(ready, collisions: ["cube"], way_out: "Open the comparison.").reason,
      Outcome.closed(struct!(Round, @picked))
    ]

    for reason <- reasons, do: assert(reason =~ ~r/\. [^.]+[^.]\.\z/, reason)
  end

  @tag spec: "agents.proposals.screens.pick"
  test "a proposal is takeable on its measured parts unless the caller counts them" do
    ready = proposal(:stopped, %{"changed" => ["cube"], "parts" => 1})
    assert Outcome.takeable?(ready)
    refute Outcome.takeable?(ready, 0)
    refute Outcome.takeable?(proposal(:stopped, %{"changed" => ["cube"], "parts" => 0}))
    refute Outcome.takeable?(proposal(:running, %{"changed" => ["cube"]}))
    refute Outcome.takeable?(%{ready | project: nil})
  end

  # The stage reads outcomes of a round cut to `metrics/0`. The generator fills
  # every metric a turn records, so a read added to `of/2` and left out of the
  # list gives a different outcome here.
  property "an outcome reads no metric the stage cuts away" do
    check all(
            state <- member_of([:queued, :running, :done, :stopped, :failed]),
            failure <- member_of([nil, "The agent crashed.", "The agent turn ran out of time."]),
            project <- member_of([nil, %Project{id: "fork", slug: "fork", dir: "/nonexistent"}]),
            measured <- measured_metrics(),
            recorded <- recorded_metrics()
          ) do
      proposal = %Proposal{
        id: "p",
        state: state,
        failure: failure,
        project: project,
        metrics: Map.merge(recorded, measured)
      }

      cut = %{proposal | metrics: Map.take(proposal.metrics, Outcome.metrics())}
      assert Outcome.of(cut) == Outcome.of(proposal)
    end
  end

  defp measured_metrics do
    fixed_map(%{
      "parts" => integer(0..3),
      "changed" => one_of([constant(nil), boolean(), list_of(member_of(~w(cube lid)))]),
      "uncopied" => list_of(member_of(["Latch study", "Hinge"]), max_length: 2),
      "has_question" => boolean()
    })
  end

  defp recorded_metrics do
    fixed_map(%{
      "started_at" => constant("2026-11-18T10:00:00Z"),
      "finished_at" => constant("2026-11-18T10:20:00Z"),
      "minutes" => float(min: 0.0, max: 60.0),
      "first_picture_seconds" => one_of([constant(nil), integer(0..600)]),
      "tool_calls" => integer(0..40),
      "tokens" => one_of([constant(nil), integer(0..100_000)]),
      "cost_usd" => one_of([constant(nil), float(min: 0.0, max: 5.0)]),
      "payer" => member_of([nil, "api_key", "plan", "clay"]),
      "plan" => member_of([nil, "max"]),
      "pricing_basis" => member_of([nil, "Reference rates"]),
      "render_ok" => member_of([nil, true, false]),
      "checks" => member_of([nil, %{"pass" => 2, "warn" => 1, "fail" => 0}]),
      "summary" => string(:alphanumeric, max_length: 12),
      "changed_objects" => list_of(member_of(~w(cube lid))),
      "only_in_draft" => boolean(),
      "fit" => member_of([nil, %{"pass" => true}]),
      "mechanics" => member_of([nil, %{"pass" => false}]),
      "warning" => member_of([nil, "Copy checks did not finish. Their result is unknown"]),
      "first_run" => member_of([nil, %{"state" => "done"}]),
      "discarded" => member_of([nil, "draft-a"]),
      "setup" => member_of([nil, "saving", "copying", "preparing", "starting"])
    })
  end

  test "a round without a baseline to compare reports no movement" do
    assert Outcome.main_state(nil, %Project{id: "main", slug: "main", dir: "/nonexistent/main"}) ==
             %{moved?: false, changed: [], collisions: %{}, names: %{}}
  end
end
