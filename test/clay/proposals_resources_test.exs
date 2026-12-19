defmodule Clay.ProposalsResourcesTest do
  # shared: application config workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  alias Clay.{Jobs, Projects, Proposals, Repo}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "clay-proposal-resources-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    previous = Application.get_env(:clay, :workspace)
    Application.put_env(:clay, :workspace, root)

    on_exit(fn ->
      Application.put_env(:clay, :workspace, previous)
      Clay.TestTasks.settle_and_rm_rf!(root)
    end)

    {:ok, project} = Projects.create("Resources")
    %{project: project}
  end

  @tag spec: "agents.proposals.limits"
  test "two proposal draft renders leave a slot for the parent", %{project: project} do
    supervisor = start_supervised!({Task.Supervisor, []})
    parent = self()
    fork = %{project | id: Ecto.UUID.generate(), parent_id: project.id}
    draft = Map.put(%{"id" => "proposal-draft"}, :project, fork)

    tasks =
      for n <- 1..2 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          Clay.MCP.DraftCalls.running("measure", draft, fn ->
            send(parent, {:entered, n})

            receive do
              :release -> :ok
            end
          end)
        end)
      end

    assert_receive {:entered, 1}
    assert_receive {:entered, 2}

    ordinary =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Clay.MCP.DraftCalls.with_slot(fn -> :parent_ran end)
      end)

    assert Task.await(ordinary, 1_000) == :parent_ran
    for task <- tasks, do: send(task.pid, :release)
    for task <- tasks, do: assert(Task.await(task) == :ok)
  end

  @tag spec: ["agents.proposals.metrics", "agents.proposals_multicam.queue"]
  test "checks use their own executable queue with two slots", %{project: project} do
    proposal = %Clay.Proposals.Proposal{
      id: Ecto.UUID.generate(),
      project_id: project.id,
      state: :done,
      metrics: %{"changed" => ["main"], "started_at" => DateTime.to_iso8601(DateTime.utc_now())}
    }

    assert :ok = Proposals.schedule_checks(proposal)
    record = Repo.get_by!(Jobs.Record, project_id: project.id, kind: "proposal_checks")
    on_exit(fn -> Jobs.take_callback(record.id) end)
    assert Repo.get!(Oban.Job, record.oban_id).queue == "proposal_checks"
    assert Application.fetch_env!(:clay, Oban)[:queues][:proposal_checks] == 2
  end

  @tag spec: "agents.proposals.metrics"
  test "the first measurement is saved before asynchronous summaries can start", %{
    project: parent
  } do
    started = DateTime.utc_now()

    {child, round, proposal} =
      contender(parent, :running, %{"started_at" => DateTime.to_iso8601(started)})

    Clay.Chat.append(child, :tool, name: "get_reference", text: "Reference")
    Clay.Chat.subscribe(parent.id)
    supervisor = start_supervised!({Task.Supervisor, []})
    :sys.suspend(Clay.TaskSup)

    client =
      Task.Supervisor.async_nolink(supervisor, fn -> Proposals.turn_finished(child, started) end)

    try do
      assert_receive {:round, id}
      assert id == round.id

      assert %{"tool_calls" => 1} =
               Repo.get!(Clay.Proposals.Proposal, proposal.id).metrics["first_run"]
    after
      :sys.resume(Clay.TaskSup)
    end

    assert Task.await(client) == :ok
    assert_receive {:round, id}
    assert id == round.id
    assert Repo.get!(Clay.Proposals.Proposal, proposal.id).state == :done
  end

  @tag spec: "agents.proposals.metrics"
  test "restart recovery reschedules a completed proposal's missing checks", %{project: parent} do
    {child, _round, proposal} =
      contender(parent, :done, %{
        "started_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "changed" => ["main"]
      })

    Proposals.schedule_checks(proposal)
    Jobs.recover()
    assert :ok = Proposals.recover()

    records =
      Repo.all(
        from j in Jobs.Record, where: j.project_id == ^child.id and j.kind == "proposal_checks"
      )

    on_exit(fn -> Enum.each(records, &Jobs.take_callback(&1.id)) end)
    assert length(records) == 2
    assert Enum.any?(records, &(Repo.get!(Oban.Job, &1.oban_id).state == "available"))
  end

  @tag spec: "agents.proposals.metrics"
  test "a finished contender's checks wait until the round's last turn ends", %{project: parent} do
    started = DateTime.utc_now()
    round = Clay.ProposalFixtures.round!(parent, "A lid")

    # A part only the baseline has, so each contender counts as changed.
    Clay.Proposals.Round
    |> Repo.get!(round.id)
    |> Ecto.Changeset.change(baseline: %{"objects" => %{"ghost" => "gone"}})
    |> Repo.update!()

    [first, second] =
      for p <- round.proposals do
        metrics = Map.put(p.metrics, "started_at", DateTime.to_iso8601(started))
        Repo.update!(Ecto.Changeset.change(p, state: :running, metrics: metrics))
        p.project
      end

    on_exit(fn ->
      for j <- Repo.all(from j in Jobs.Record, where: j.kind == "proposal_checks"),
          do: Jobs.take_callback(j.id)
    end)

    finish_turn(first, started)
    assert Repo.get_by!(Clay.Proposals.Proposal, project_id: first.id).state == :done
    assert {checks(first), checks(second)} == {0, 0}

    finish_turn(second, started)
    assert {checks(first), checks(second)} == {1, 1}

    # Scheduling the same turn again adds nothing.
    Proposals.schedule_checks(Repo.get_by!(Clay.Proposals.Proposal, project_id: first.id))
    assert checks(first) == 1
  end

  # turn_finished hands the measurement to a Clay.TaskSup task; wait for it.
  defp finish_turn(child, started) do
    before = Task.Supervisor.children(Clay.TaskSup)
    :ok = Proposals.turn_finished(child, started)

    for pid <- Task.Supervisor.children(Clay.TaskSup) -- before do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000
    end
  end

  defp checks(child) do
    Repo.aggregate(
      from(j in Jobs.Record, where: j.project_id == ^child.id and j.kind == "proposal_checks"),
      :count
    )
  end

  defp contender(parent, state, metrics) do
    round = Clay.ProposalFixtures.round!(parent, "A proposal")
    [proposal | _] = round.proposals
    child = proposal.project

    proposal =
      proposal
      |> Ecto.Changeset.change(state: state, metrics: Map.merge(proposal.metrics, metrics))
      |> Repo.update!()

    {child, round, proposal}
  end
end
