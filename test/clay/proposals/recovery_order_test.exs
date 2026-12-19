defmodule Clay.Proposals.RecoveryOrderTest do
  # shared: application config proposal_recovery, claude, codex, workspace is global
  use Clay.DataCase, async: false
  @moduletag area: :history
  alias Clay.{Agent, Chat, Jobs, Projects, Repo, RuntimeRecovery}
  alias Clay.Proposals.{Proposal, Round}
  @moduletag :tmp_dir
  @moduletag spec: ["clay.local_service.recovery", "agents.proposals.metrics"]

  setup %{tmp_dir: tmp} do
    tasks = Clay.TestTasks.snapshot()
    {:ok, tmp} = Clay.SafePath.resolve(tmp, ".")

    keys = [:workspace, :proposal_recovery, :claude, :codex]
    previous = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})
    Application.put_env(:clay, :workspace, tmp)
    Application.put_env(:clay, :proposal_recovery, true)
    Clay.ProposalCLI.install(tmp)

    on_exit(fn ->
      RuntimeRecovery.reset()
      Clay.TestTasks.cleanup(tasks)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Clay.AgentSup),
          id when is_binary(id) <- Registry.keys(Clay.AgentRegistry, pid),
          {:ok, project} <- [Projects.get(id)],
          String.starts_with?(project.dir, tmp <> "/") do
        DynamicSupervisor.terminate_child(Clay.AgentSup, pid)
      end

      for {key, value} <- previous do
        case value do
          {:ok, config} -> Application.put_env(:clay, key, config)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    :ok
  end

  @tag capture_log: true
  test "the production worker executes job cleanup before picks and proposal resumption" do
    {:ok, parent} = Projects.create("Phase order")
    started = DateTime.to_iso8601(DateTime.utc_now())

    checked_round = Clay.ProposalFixtures.round!(parent, "Checked contender")
    [checked | _] = checked_round.proposals

    checked =
      Repo.update!(
        Ecto.Changeset.change(checked,
          state: :done,
          metrics: Map.merge(checked.metrics, %{"started_at" => started, "changed" => ["main"]})
        )
      )

    old_job = Jobs.start(checked.project_id, "proposal_checks", fn _ -> {:ok, "old"} end)

    picking_round = Clay.ProposalFixtures.round!(parent, "Interrupted pick")

    Repo.update!(
      Ecto.Changeset.change(picking_round,
        pick_state: "picking",
        pick_data: %{"backup" => "missing"}
      )
    )

    queued_round = Clay.ProposalFixtures.round!(parent, "Never started")
    [queued | _] = queued_round.proposals
    queued = Repo.update!(Ecto.Changeset.change(queued, state: :queued))

    {RuntimeRecovery, options} = startup()
    observed = start_supervised!({Elixir.Agent, fn -> [] end})

    wrapped =
      Enum.map(Keyword.fetch!(options, :recoveries), fn {mod, fun, args} ->
        {__MODULE__, :observe_phase, [observed, mod, fun, args]}
      end)

    recovery = start_supervised!({RuntimeRecovery, Keyword.put(options, :recoveries, wrapped)})
    ref = Process.monitor(recovery)
    assert_receive {:DOWN, ^ref, :process, ^recovery, :normal}, 10_000
    refute RuntimeRecovery.pending?()

    executed = Elixir.Agent.get(observed, & &1)
    jobs = Enum.find_index(executed, &(&1 == {Clay.Jobs, :recover}))
    picks = Enum.find_index(executed, &(&1 == {Clay.Proposals, :recover_picks}))
    proposals = Enum.find_index(executed, &(&1 == {Clay.Proposals, :recover}))
    assert is_integer(jobs) and is_integer(picks) and is_integer(proposals)
    assert jobs < picks
    assert picks < proposals

    # Observable cross-phase effects: old check job cancelled before replacement scheduled,
    # interrupted pick rolled back, and never-started queued contender handed off.
    assert Repo.get!(Oban.Job, Repo.get!(Jobs.Record, old_job).oban_id).state == "cancelled"
    jobs_rows = Repo.all(from j in Jobs.Record, where: j.project_id == ^checked.project_id)
    on_exit(fn -> Enum.each(jobs_rows, &Jobs.take_callback(&1.id)) end)
    assert length(jobs_rows) == 2
    assert Repo.get!(Round, picking_round.id).pick_state == "failed"
    assert Repo.get!(Proposal, queued.id).state == :running

    await_ready(queued.project)
    Clay.ProposalCLI.finish(queued.project, queued.backend)
    await_done(queued.project)
  end

  test "pre-boot contenders updated after boot remain active whether running or queued" do
    {:ok, parent} = Projects.create("Existing contender")
    round = Clay.ProposalFixtures.round!(parent, "Original")
    [running_proposal, queued_proposal] = round.proposals
    running_proposal = Repo.update!(Ecto.Changeset.change(running_proposal, state: :queued))

    {RuntimeRecovery, options} = startup()
    booted_at = Keyword.fetch!(options, :booted_at)
    assert DateTime.before?(running_proposal.inserted_at, booted_at)
    assert DateTime.before?(queued_proposal.inserted_at, booted_at)

    metrics = %{"started_at" => DateTime.to_iso8601(DateTime.utc_now()), "changed" => []}

    current_running =
      Repo.update!(Ecto.Changeset.change(running_proposal, state: :running, metrics: metrics))

    current_queued = Repo.update!(Ecto.Changeset.change(queued_proposal, state: :queued))
    refute DateTime.before?(current_running.updated_at, booted_at)
    refute DateTime.before?(current_queued.updated_at, booted_at)
    assert is_nil(current_queued.metrics["started_at"])

    recovery = start_supervised!({RuntimeRecovery, options})
    ref = Process.monitor(recovery)
    assert_receive {:DOWN, ^ref, :process, ^recovery, reason}, 10_000
    assert reason in [:normal, :noproc]

    assert Repo.get!(Proposal, running_proposal.id).state == :running
    assert Repo.get!(Proposal, running_proposal.id).metrics == metrics
    assert Repo.get!(Proposal, queued_proposal.id).state == :queued
    assert is_nil(Repo.get!(Proposal, queued_proposal.id).metrics["started_at"])
    assert Chat.history(queued_proposal.project) == []
  end

  def observe_phase(agent, mod, fun, args) do
    Elixir.Agent.update(agent, &(&1 ++ [{mod, fun}]))
    apply(mod, fun, args)
  end

  defp startup do
    Enum.find(Clay.Application.children(:control), &match?({RuntimeRecovery, _}, &1))
  end

  defp await_ready(project) do
    Chat.subscribe(project.id)
    Chat.subscribe(project.parent_id)

    wait_until(fn ->
      File.exists?(Clay.Project.path(project, "test-gate")) and
        Enum.any?(Chat.history(project), &(&1["kind"] == "tool"))
    end)
  end

  defp await_done(project) do
    Chat.subscribe(project.id)
    Chat.subscribe(project.parent_id)

    wait_until(fn ->
      proposal = Repo.get_by!(Proposal, project_id: project.id)
      Agent.last_status(project.id) == :idle and proposal.state == :done
    end)
  end

  defp wait_until(fun) do
    if fun.() do
      :ok
    else
      receive do
        _event -> wait_until(fun)
      after
        10_000 -> flunk("The expected proposal event did not arrive")
      end
    end
  end
end
