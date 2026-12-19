defmodule Clay.Studio.CuesTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  alias Clay.Accounts.Scope
  alias Clay.Studio.Cues
  alias Clay.{Projects, Repo}
  alias Clay.Projects.Record

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env!(:clay, :workspace)
    Application.put_env(:clay, :workspace, tmp)
    on_exit(fn -> Application.put_env(:clay, :workspace, previous) end)
    actor = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    other = Scope.for_user(Clay.AccountsFixtures.user_fixture())
    {:ok, project} = Projects.create(actor, "Cues")
    {:ok, foreign} = Projects.create(other, "Cues")
    server = start_supervised!({Cues, name: nil})
    %{actor: actor, other: other, project: project, foreign: foreign, server: server}
  end

  defp attrs(changes \\ %{}) do
    Map.merge(
      %{
        turn_id: "turn-1",
        feed_id: "main",
        generation: 1,
        kind: :part_completed,
        targets: ["part"],
        result: %{h: "raw-stl-hash"}
      },
      changes
    )
  end

  defp publish(ctx, changes \\ %{}),
    do: Cues.publish(ctx.actor, ctx.project.id, attrs(changes), ctx.server)

  defp next(ref) do
    assert_receive {:studio_cues, ^ref, page}, 2000
    page
  end

  defp collect(ref, server, until_seq, acc \\ []) do
    collect_until(ref, server, &(&1.through_seq == until_seq), acc)
  end

  defp collect_until(ref, server, complete?, acc \\ []) do
    page = next(ref)
    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq, server)

    if complete?.(page),
      do: Enum.reverse([page | acc]),
      else: collect_until(ref, server, complete?, [page | acc])
  end

  @tag spec: ["clay.studio_cues.envelope", "clay.studio_cues.bounded"]
  test "100 completed parts and phase spam arrive in ordered bounded batches", ctx do
    for n <- 1..100,
        do: assert(match?({:ok, _}, publish(ctx, %{kind: :phase, result: %{phase: n}})))

    for n <- 1..100, do: assert({:ok, %{seq: _seq}} = publish(ctx, %{targets: ["part-#{n}"]}))
    # Phases coalesce per 500 ms window, so a slow publication admits one more
    # phase row; the terminal's sequence is whatever the journal assigned.
    assert {:ok, %{seq: terminal}} = publish(ctx, %{kind: :turn_completed, targets: []})
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    pages = collect(ref, ctx.server, terminal)
    rows = Enum.flat_map(pages, & &1.cues)
    assert Enum.map(rows, & &1.seq) == Enum.to_list(1..terminal)
    assert Enum.count(rows, &(&1.kind == :phase)) == terminal - 101

    assert Enum.map(Enum.filter(rows, &(&1.kind == :part_completed)), & &1.targets) ==
             Enum.map(1..100, &["part-#{&1}"])

    assert List.last(rows).kind == :turn_completed
    assert Enum.all?(pages, &(length(&1.cues) <= 64 and &1.topic == "studio:#{ctx.project.id}"))

    assert Enum.all?(
             rows,
             &(&1.project_id == ctx.project.id and &1.turn_id == "turn-1" and &1.generation == 1)
           )

    times = Enum.map(rows, & &1.at_ms)
    assert times == Enum.sort(times)
    assert Enum.all?(times, &(&1 >= 0))
  end

  @tag spec: "clay.studio_cues.bounded"
  test "phase coalesces to the latest row at two per second", ctx do
    assert {:ok, _} = publish(ctx, %{kind: :phase, result: "first"})
    for n <- 1..100, do: assert({:ok, _} = publish(ctx, %{kind: :phase, result: n}))
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    pages = collect_until(ref, ctx.server, &Enum.any?(&1.cues, fn cue -> cue.result == 100 end))
    rows = Enum.flat_map(pages, & &1.cues)
    assert hd(rows).result == "first"
    assert List.last(rows).result == 100
    assert Enum.map(rows, & &1.seq) == Enum.to_list(1..length(rows))
    assert Enum.map(tl(rows), & &1.result) == Enum.sort(Enum.map(tl(rows), & &1.result))

    for [first, next] <- Enum.chunk_every(rows, 2, 1, :discard),
        do: assert(next.at_ms - first.at_ms >= 500)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "a continuously acknowledged burst never exceeds fifteen envelopes in a rolling second",
       ctx do
    for n <- 1..65, do: assert({:ok, _} = publish(ctx, %{targets: ["part-#{n}"]}))
    assert {:ok, default_ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert %{from_seq: 1, through_seq: 64} = next(default_ref)

    server = start_supervised!({Cues, name: nil, page_size: 1}, id: :rate_cues)
    ctx = %{ctx | server: server}
    for n <- 1..16, do: assert({:ok, _} = publish(ctx, %{targets: ["part-#{n}"]}))
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)

    times =
      for _ <- 1..17 do
        page = next(ref)
        at = System.monotonic_time(:millisecond)
        assert :ok = Cues.ack(ref, page.turn_id, page.through_seq, ctx.server)
        at
      end

    for time <- times, do: assert(Enum.count(times, &(&1 >= time and &1 < time + 1000)) <= 15)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "a stalled subscriber holds one page and capacity refuses before accepting a lossless row",
       ctx do
    server = start_supervised!({Cues, name: nil, max_rows: 2}, id: :tiny_cues)
    ctx = %{ctx | server: server}
    assert {:ok, %{seq: 1}} = publish(ctx)
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
    page = next(ref)
    assert {:ok, %{seq: 2}} = publish(ctx)
    assert {:error, :backpressure} = publish(ctx)
    assert {:ok, %{seq: 3}} = publish(ctx, %{kind: :turn_completed})
    refute_receive {:studio_cues, ^ref, _}, 180
    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq, server)
    assert %{through_seq: 3, cues: [%{seq: 2}, %{seq: 3, kind: :turn_completed}]} = next(ref)
    assert {:error, :invalid_cue} = publish(ctx, %{result: String.duplicate("x", 8193)})
  end

  @tag spec: ["clay.studio_cues.bounded", "clay.studio_cues.recovery"]
  test "a stalled tab visits every retained completed turn in order", ctx do
    assert {:ok, fast} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert {:ok, slow} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed})
    first = next(slow)

    for n <- 1..3 do
      if n > 1,
        do: assert({:ok, _} = publish(ctx, %{turn_id: "turn-#{n}", kind: :turn_completed}))

      page = next(fast)
      assert page.turn_id == "turn-#{n}"
      assert :ok = Cues.ack(fast, page.turn_id, page.through_seq, ctx.server)
    end

    assert :ok = Cues.ack(slow, first.turn_id, first.through_seq, ctx.server)
    assert %{turn_id: "turn-2", from_seq: 1, snapshot: false} = second = next(slow)
    assert :ok = Cues.ack(slow, second.turn_id, second.through_seq, ctx.server)
    assert %{turn_id: "turn-3", snapshot: false} = next(slow)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "acknowledged row capacity always admits each end-of-turn kind", ctx do
    server = start_supervised!({Cues, name: nil, max_rows: 2}, id: :terminal_cues)
    ctx = %{ctx | server: server}
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)

    for {kind, n} <- Enum.with_index([:turn_completed, :turn_stopped, :turn_failed], 1) do
      turn = "terminal-#{n}"
      assert {:ok, _} = publish(ctx, %{turn_id: turn})
      assert {:ok, _} = publish(ctx, %{turn_id: turn})
      collect(ref, server, 2)
      assert {:ok, %{seq: 3}} = publish(ctx, %{turn_id: turn, kind: kind})
      pages = collect(ref, server, 3)
      assert List.last(List.last(pages).cues).kind == kind
    end
  end

  @tag spec: ["clay.studio_cues.bounded", "clay.studio_cues.recovery"]
  test "byte pressure retires completed turns and publication keeps recovering", ctx do
    server = start_supervised!({Cues, name: nil, max_bytes: 1000}, id: :recovering_cues)
    ctx = %{ctx | server: server}
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed, result: String.duplicate("x", 700)})
    page = next(ref)
    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq, server)

    for n <- 2..8 do
      turn = "turn-#{n}"
      assert {:ok, _} = publish(ctx, %{turn_id: turn})
      assert {:ok, %{seq: terminal}} = publish(ctx, %{turn_id: turn, kind: :turn_completed})
      pages = collect(ref, server, terminal)
      assert Enum.all?(pages, &(&1.turn_id == turn))

      assert Enum.map(Enum.flat_map(pages, & &1.cues), & &1.kind) ==
               [:part_completed, :turn_completed]

      state = :sys.get_state(server)
      assert state.bytes + state.pending_bytes <= 1000
      assert length(state.projects[ctx.project.id].order) <= 20

      assert state.bytes ==
               Enum.sum(
                 for {_, project} <- state.projects, {_, turn} <- project.turns, do: turn.bytes
               )
    end

    assert {:ok, nil} = Cues.resume(ref, {"turn-1", 1}, server)
    assert %{turn_id: "turn-8", snapshot: true} = next(ref)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "project pressure reclaims completed projects without evicting active work", ctx do
    server = start_supervised!({Cues, name: nil, max_projects: 2}, id: :project_cues)
    assert {:ok, _} = Cues.publish(ctx.actor, ctx.project.id, attrs(), server)

    assert {:ok, _} =
             Cues.publish(ctx.other, ctx.foreign.id, attrs(%{kind: :turn_completed}), server)

    {:ok, third} = Projects.create(ctx.actor, "Third")
    assert {:ok, _} = Cues.publish(ctx.actor, third.id, attrs(), server)
    assert {:ok, mine} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
    assert {:ok, {"turn-1", 1}} = Cues.resume(mine, {"turn-1", 1}, server)
    assert {:ok, theirs} = Cues.subscribe(ctx.other, ctx.foreign.id, [], server)
    assert {:ok, nil} = Cues.resume(theirs, {"turn-1", 1}, server)
    {:ok, fourth} = Projects.create(ctx.actor, "Fourth")
    assert {:error, :backpressure} = Cues.publish(ctx.actor, fourth.id, attrs(), server)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "the row cap includes the reserved terminal row", ctx do
    limits = %{row_cap: 4096, byte_cap: 16 * 1024 * 1024, page_size: 64, max_subscribers: 256}
    assert Cues.limits(ctx.server) == limits
    raised = [row_cap: 10_000, byte_cap: 32 * 1024 * 1024, page_size: 500, max_subscribers: 1000]
    assert Cues.limits(start_supervised!({Cues, [name: nil] ++ raised}, id: :raised)) == limits
    cap = 8
    server = start_supervised!({Cues, name: nil, row_cap: cap}, id: :row_cap)
    ctx = %{ctx | server: server}
    for _ <- 1..(cap - 1), do: assert({:ok, _} = publish(ctx))
    assert {:error, :backpressure} = publish(ctx)
    assert {:ok, %{seq: ^cap}} = publish(ctx, %{kind: :turn_failed})
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
    assert %{through_seq: ^cap, cues: cues} = next(ref)
    assert length(cues) == cap
    assert List.last(cues).kind == :turn_failed
    # Byte accounting has no public read API.
    state = :sys.get_state(ctx.server)
    assert state.reserved_bytes == 0
    assert state.bytes + state.pending_bytes <= state.byte_cap
  end

  @tag spec: ["clay.studio_cues.bounded", "clay.studio_cues.recovery"]
  test "the hard global byte cap reserves termination and expired tabs reset after reclamation",
       ctx do
    cap = 48 * 1024
    server = start_supervised!({Cues, name: nil, byte_cap: cap}, id: :byte_cap)
    ctx = %{ctx | server: server}
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    payload = String.duplicate("x", 8160)
    assert {:ok, _} = publish(ctx, %{result: payload})
    held = next(ref)

    filled =
      Enum.reduce_while(1..8, false, fn _, _ ->
        case publish(ctx, %{result: payload}) do
          {:ok, _} -> {:cont, false}
          {:error, :backpressure} -> {:halt, true}
        end
      end)

    assert filled
    state = :sys.get_state(ctx.server)
    assert state.reserved_bytes > 0
    assert state.bytes + state.pending_bytes + state.reserved_bytes <= cap
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed, result: payload})
    state = :sys.get_state(ctx.server)
    assert state.reserved_bytes == 0
    assert state.bytes <= cap

    assert {:ok, _} = publish(ctx, %{turn_id: "next", result: payload})
    assert :ok = Cues.ack(ref, held.turn_id, held.through_seq, ctx.server)
    assert %{turn_id: "next", snapshot: true, from_seq: 1} = next(ref)
    assert {:ok, nil} = Cues.resume(ref, {"turn-1", 0}, ctx.server)
  end

  @tag spec: ["clay.studio_cues.recovery", "clay.studio_cues.envelope"]
  test "snapshot, known cursor, gaps and stale generations agree on terminal state", ctx do
    assert {:ok, %{seq: 1}} = publish(ctx)
    assert {:ok, %{seq: 2}} = publish(ctx, %{generation: 2, result: "new mesh"})
    assert {:error, :stale_generation} = publish(ctx)
    assert {:ok, %{seq: 3}} = publish(ctx, %{generation: 2, kind: :turn_completed})
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert %{snapshot: true, from_seq: 1, through_seq: 3, cues: rows} = next(ref)
    assert Enum.map(rows, & &1.seq) == [2, 3]
    assert List.last(rows).kind == :turn_completed
    assert :ok = Cues.ack(ref, "turn-1", 3, ctx.server)
    assert {:error, :invalid_ack} = Cues.ack(ref, "turn-1", 3, ctx.server)
    assert {:ok, {"turn-1", 1}} = Cues.resume(ref, {"turn-1", 1}, ctx.server)
    assert %{snapshot: false, from_seq: 2, through_seq: 3, cues: ^rows} = next(ref)
    assert {:ok, nil} = Cues.resume(ref, {"turn-1", 999}, ctx.server)
    assert %{snapshot: true, from_seq: 1, through_seq: 3, cues: ^rows} = next(ref)
    assert {:error, :turn_closed} = publish(ctx, %{generation: 2})
  end

  @tag spec: ["clay.studio_cues.owner_bridge", "clay.project_access.tenant_boundary"]
  test "foreign subscriptions, publications, project IDs and draft feed identities are refused",
       ctx do
    assert {:error, :forbidden} = Cues.subscribe(ctx.other, ctx.project.id, [], ctx.server)
    assert {:error, :forbidden} = Cues.publish(ctx.other, ctx.project.id, attrs(), ctx.server)
    assert {:error, :forbidden_feed} = publish(ctx, %{feed_id: ctx.foreign.id})
    assert {:ok, draft} = Clay.Workpad.Drafts.open(ctx.project, "Own draft")
    assert {:ok, foreign_draft} = Clay.Workpad.Drafts.open(ctx.foreign, "Foreign draft")
    assert {:error, :forbidden_feed} = publish(ctx, %{feed_id: "draft:#{foreign_draft["id"]}"})

    assert {:ok, cue} =
             publish(ctx, %{feed_id: "draft:#{draft["id"]}", project_id: ctx.foreign.id})

    assert cue.project_id == ctx.project.id
    assert cue.feed_id == "draft:#{draft["id"]}"
    assert cue.seq == 1
    assert {:ok, %{seq: 2}} = publish(ctx)
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert %{cues: [%{seq: 1, feed_id: draft_feed}, %{seq: 2, feed_id: "main"}]} = next(ref)
    assert draft_feed == cue.feed_id
  end

  @tag spec: ["clay.studio_cues.owner_bridge", "clay.project_access.persisted_ownership"]
  test "persisted ownership revokes a watching tab before its next page", ctx do
    assert {:ok, _} = publish(ctx)
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    page = next(ref)

    Repo.get!(Record, ctx.project.id)
    |> Ecto.Changeset.change(tenant_id: ctx.other.tenant_id)
    |> Repo.update!()

    assert :ok = Cues.ack(ref, page.turn_id, page.through_seq, ctx.server)
    assert_receive {:studio_cues_closed, ^ref}, 1000
    assert {:error, :not_found} = Cues.resume(ref, nil, ctx.server)
    refute_receive {:studio_cues, ^ref, _}
  end

  @tag spec: "clay.studio_cues.recovery"
  test "a watcher follows a new turn and twenty retained completed turns bound history", ctx do
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)

    for n <- 1..21 do
      assert {:ok, %{seq: 1}} = publish(ctx, %{turn_id: "turn-#{n}", kind: :turn_completed})
      page = next(ref)
      assert page.turn_id == "turn-#{n}"
      assert page.snapshot == (n == 1)
      assert :ok = Cues.ack(ref, page.turn_id, page.through_seq, ctx.server)
    end

    assert {:ok, nil} = Cues.resume(ref, {"turn-1", 1}, ctx.server)
    assert %{turn_id: "turn-21", snapshot: true, cues: [%{kind: :turn_completed}]} = next(ref)
  end

  @tag spec: ["clay.studio_cues.owner_bridge", "clay.studio_cues.bounded"]
  test "queued acknowledgements preserve ownership and the exact in-flight cursor", ctx do
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert {:ok, %{seq: 1}} = publish(ctx)
    assert %{through_seq: 1} = next(ref)
    assert {:ok, %{seq: 2}} = publish(ctx, %{kind: :turn_completed})
    assert :ok = Cues.ack_async(ref, "turn-1", 999, ctx.server)
    parent = self()

    start_supervised!(
      {Task,
       fn ->
         :ok = Cues.ack_async(ref, "turn-1", 1, ctx.server)
         Cues.limits(ctx.server)
         send(parent, {:foreign_ack_drained, ref})
       end}
    )

    assert_receive {:foreign_ack_drained, ^ref}
    Cues.limits(ctx.server)
    refute_receive {:studio_cues, ^ref, _}, 200

    assert :ok = Cues.ack_async(ref, "turn-1", 1, ctx.server)
    assert %{through_seq: 2, cues: [%{kind: :turn_completed}]} = next(ref)
  end

  @tag spec: ["clay.studio_cues.owner_bridge", "clay.studio_cues.bounded"]
  test "removed drafts disappear and handles belong to a live calling process", ctx do
    assert {:ok, draft} = Clay.Workpad.Drafts.open(ctx.project, "Temporary")
    assert {:ok, %{seq: 1}} = publish(ctx, %{feed_id: "draft:#{draft["id"]}"})
    assert :ok = Clay.Workpad.Drafts.discard(ctx.project, draft["id"])
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    assert %{through_seq: 1, cues: []} = next(ref)
    parent = self()

    task =
      start_supervised!(
        {Task,
         fn ->
           send(parent, {:foreign_ack, Cues.ack(ref, "turn-1", 1, ctx.server)})
           {:ok, own_ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
           send(parent, {:own_ref, own_ref})
         end}
      )

    monitor = Process.monitor(task)
    assert_receive {:foreign_ack, {:error, :invalid_ack}}
    assert_receive {:own_ref, own_ref}
    assert_receive {:DOWN, ^monitor, :process, ^task, _}
    # The DOWN is sent to both the test and service. A refused resume also proves
    # that the dead process's handle cannot be borrowed by this process.
    assert {:error, :not_found} = Cues.resume(own_ref, nil, ctx.server)
    assert :ok = Cues.unsubscribe(ref, ctx.server)
    assert {:error, :not_found} = Cues.unsubscribe(ref, ctx.server)
    assert {:error, :not_found} = Cues.resume(ref, nil, ctx.server)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "the byte budget includes the replacement phase waiting for admission", ctx do
    server = start_supervised!({Cues, name: nil, max_bytes: 1000}, id: :byte_cues)
    ctx = %{ctx | server: server}
    assert {:ok, _} = publish(ctx, %{kind: :phase, result: "initial"})

    assert {:error, :backpressure} =
             publish(ctx, %{kind: :phase, result: String.duplicate("x", 800)})

    assert {:ok, :coalesced} = publish(ctx, %{kind: :phase, result: "latest"})
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed, result: "finished"})

    assert {:error, :backpressure} =
             publish(ctx, %{turn_id: "unaccepted-turn", result: String.duplicate("x", 900)})

    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)

    assert %{cues: [%{result: "initial"}, %{kind: :turn_completed, result: "finished"}]} =
             next(ref)
  end

  @tag spec: [
         "clay.studio_cues.envelope",
         "clay.local_service.recovery",
         "agents.proposals.metrics",
         "agents.proposals.retention"
       ]
  test "cue validation and supervision preserve worker and recovery boundaries" do
    assert {:error, :invalid_cue} = Clay.Studio.Cue.validate(Map.delete(attrs(), :result))
    assert {:error, :invalid_cue} = Clay.Studio.Cue.validate(attrs(%{turn_id: ""}))
    assert {:error, :invalid_cue} = Clay.Studio.Cue.validate(attrs(%{generation: -1}))
    assert {:error, :invalid_cue} = Clay.Studio.Cue.validate(attrs(%{kind: :invented}))

    for call <- ["", 123, String.duplicate("x", 129)] do
      assert {:error, :invalid_cue} = Clay.Studio.Cue.validate(attrs(%{tool_call_id: call}))
    end

    assert {:ok, %{tool_call_id: "call-1"}} =
             Clay.Studio.Cue.validate(attrs(%{tool_call_id: "call-1"}))

    assert {:ok, valid} = Clay.Studio.Cue.validate(attrs(%{project_id: "forged"}))
    refute Map.has_key?(valid, :project_id)
    children = Clay.Application.children(:control)
    cue_index = Enum.find_index(children, &(&1 == Cues))
    recovery_index = Enum.find_index(children, &match?({Clay.RuntimeRecovery, _}, &1))
    assert is_integer(cue_index) and cue_index < recovery_index
    refute Cues in Clay.Application.children(:worker)
    # Cues casts to the writer by name, so the writer starts first.
    writer_index = Enum.find_index(children, &(&1 == Clay.Studio.ReelWriter))
    assert is_integer(writer_index) and writer_index < cue_index
    refute Clay.Studio.ReelWriter in Clay.Application.children(:worker)
  end

  @tag spec: "clay.studio_cues.recovery"
  test "even a coalesced new-generation phase immediately rejects old render work", ctx do
    assert {:ok, _} = publish(ctx, %{kind: :phase})
    assert {:ok, :coalesced} = publish(ctx, %{kind: :phase, generation: 2})
    assert {:error, :stale_generation} = publish(ctx, %{generation: 1})
    assert {:ok, _} = publish(ctx, %{kind: :turn_completed, generation: 2})
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)

    assert %{cues: [%{kind: :turn_completed, generation: 2}], generations: %{"main" => 2}} =
             next(ref)
  end

  @tag spec: "clay.studio_cues.bounded"
  test "subscriptions past the subscriber cap are refused", ctx do
    server = start_supervised!({Cues, name: nil, max_subscribers: 2}, id: :subscriber_cap)

    for _ <- 1..2,
        do: assert({:ok, _} = Cues.subscribe(ctx.actor, ctx.project.id, [], server))

    assert {:error, :backpressure} = Cues.subscribe(ctx.actor, ctx.project.id, [], server)
  end

  @tag spec: "clay.studio_cues.owner_bridge"
  test "resume reauthorizes before the periodic ownership check", ctx do
    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)

    Repo.get!(Record, ctx.project.id)
    |> Ecto.Changeset.change(tenant_id: ctx.other.tenant_id)
    |> Repo.update!()

    assert {:error, :forbidden} = Cues.resume(ref, nil, ctx.server)
    assert {:error, :not_found} = Cues.resume(ref, nil, ctx.server)
  end

  @tag spec: ["clay.studio_cues.envelope", "clay.studio_cues.per_object"]
  test "measure and look cues validate and deliver endpoints and camera metadata", ctx do
    assert {:ok, _} =
             publish(ctx, %{
               kind: :measure,
               targets: ["lid", "base"],
               result: %{kind: "gap", a: [0, 0, 10], b: [0, 0, 11.5], label: "1.5 mm gap"}
             })

    assert {:ok, _} =
             publish(ctx, %{
               kind: :look,
               targets: ["lid"],
               result: %{label: "Front", camera: %{azimuth: -90, elevation: 15, fit: ["lid"]}}
             })

    assert {:ok, ref} = Cues.subscribe(ctx.actor, ctx.project.id, [], ctx.server)
    page = next(ref)
    assert Enum.map(page.cues, & &1.kind) == [:measure, :look]
    assert hd(page.cues).result.label == "1.5 mm gap"
    assert List.last(page.cues).result.camera.azimuth == -90
  end
end
