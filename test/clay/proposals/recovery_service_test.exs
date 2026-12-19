defmodule Clay.Proposals.RecoveryServiceTest do
  # shared: application config proposal_recovery, proposal_recovery_deliver, claude, codex, workspace, and global Proposals.Queue
  use Clay.DataCase, async: false
  @moduletag area: :history
  alias Clay.{Agent, Chat, Jobs, Projects, Repo, RuntimeRecovery}
  alias Clay.Proposals.{Proposal, Queue}
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    tasks = Clay.TestTasks.snapshot()
    {:ok, tmp} = Clay.SafePath.resolve(tmp, ".")

    keys = [:workspace, :proposal_recovery, :proposal_recovery_deliver, :claude, :codex]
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

  @tag spec: [
         "clay.local_service.recovery",
         "agents.proposals.metrics",
         "agents.proposals.retention"
       ]
  @tag capture_log: true
  test "the production startup sequence repairs proposals after database recovery" do
    {:ok, parent} = Projects.create("Startup proposals")
    started = DateTime.to_iso8601(DateTime.utc_now())
    running = contender(parent, :running, %{"started_at" => started, "changed" => []})
    queued = contender(parent, :queued, %{"started_at" => started, "changed" => []})
    checked = contender(parent, :done, %{"started_at" => started, "changed" => ["main"]})
    old_job = Jobs.start(checked.project_id, "proposal_checks", fn _ -> {:ok, "old"} end)

    {RuntimeRecovery, options} = startup()
    booted_at = Keyword.fetch!(options, :booted_at)

    assert [
             {Clay.Proposals, :recover_picks, []},
             {Clay.Proposals, :recover, [^booted_at]}
           ] = Clay.Proposals.Recovery.steps(booted_at)

    fresh = contender(parent, :running, %{"started_at" => started, "changed" => []})
    gate = start_supervised!({Elixir.Agent, fn -> false end})

    options =
      options
      |> Keyword.put(:retry_ms, 1)
      |> Keyword.update!(:recoveries, &[{__MODULE__, :database, [self(), gate]} | &1])

    recovery = start_supervised!({RuntimeRecovery, options})
    monitor = Process.monitor(recovery)
    assert_receive :database_unavailable
    assert RuntimeRecovery.pending?()
    assert Repo.get!(Proposal, running.id).state == :running
    assert Repo.get!(Jobs.Record, old_job).status == :running
    Elixir.Agent.update(gate, fn _ -> true end)
    assert_receive {:DOWN, ^monitor, :process, ^recovery, :normal}, 10_000
    refute RuntimeRecovery.pending?()

    assert Repo.get!(Proposal, running.id).state == :failed
    assert Repo.get!(Proposal, queued.id).state == :failed
    assert Repo.get!(Proposal, queued.id).failure =~ "follow-up"
    assert Repo.get!(Proposal, fresh.id).state == :running
    assert Repo.get!(Proposal, fresh.id).metrics == fresh.metrics
    assert Repo.get!(Oban.Job, Repo.get!(Jobs.Record, old_job).oban_id).state == "cancelled"

    jobs = Repo.all(from j in Jobs.Record, where: j.project_id == ^checked.project_id)
    on_exit(fn -> Enum.each(jobs, &Jobs.take_callback(&1.id)) end)
    assert length(jobs) == 2
    assert Enum.count(jobs, &(Repo.get!(Oban.Job, &1.oban_id).state == "available")) == 1
  end

  @tag spec: [
         "clay.local_service.recovery",
         "agents.proposals.metrics",
         "agents.proposals.retention"
       ]
  @tag capture_log: true
  test "startup recovery retries a connection failure inside queued dispatch without replaying accepted contenders or touching post-boot queued contenders" do
    {:ok, parent} = Projects.create("Queued dispatch recovery")
    round = Clay.ProposalFixtures.round!(parent, "Build a hinged lid")
    [first, second] = round.proposals

    first = Repo.update!(Ecto.Changeset.change(first, state: :queued))
    second = Repo.update!(Ecto.Changeset.change(second, state: :queued))

    post_boot_round = Clay.ProposalFixtures.round!(parent, "Post-boot request")
    [post_boot_queued | _] = post_boot_round.proposals

    {RuntimeRecovery, options} = startup()
    booted_at = Keyword.fetch!(options, :booted_at)
    assert DateTime.before?(first.updated_at, booted_at)
    assert DateTime.before?(second.updated_at, booted_at)

    # Update this contender after boot while keeping it queued with no started_at.
    post_boot_queued = Repo.update!(Ecto.Changeset.change(post_boot_queued, state: :queued))
    refute DateTime.before?(post_boot_queued.updated_at, booted_at)
    assert is_nil(post_boot_queued.metrics["started_at"])

    caller = self()
    gate = start_supervised!({Elixir.Agent, fn -> false end})
    deliveries = start_supervised!({Elixir.Agent, fn -> [] end}, id: :deliveries)

    Application.put_env(:clay, :proposal_recovery_deliver, fn project_id, request, images ->
      Elixir.Agent.update(deliveries, &(&1 ++ [project_id]))

      if project_id == second.project_id and not Elixir.Agent.get(gate, & &1) do
        send(caller, :dispatch_connection_error)
        raise DBConnection.ConnectionError, message: "connection dropped during dispatch"
      else
        Agent.deliver_proposal(project_id, request, images)
      end
    end)

    recovery = start_supervised!({RuntimeRecovery, Keyword.put(options, :retry_ms, 5)})
    monitor = Process.monitor(recovery)

    assert_receive :dispatch_connection_error, 10_000
    assert RuntimeRecovery.pending?()

    # The first contender was handed off and started, while the failed one stays queued for retry.
    assert Repo.get!(Proposal, first.id).state == :running
    assert Repo.get!(Proposal, second.id).state == :queued
    assert is_nil(Repo.get!(Proposal, second.id).failure)
    assert DateTime.before?(Repo.get!(Proposal, second.id).updated_at, booted_at)
    assert Repo.get!(Proposal, post_boot_queued.id).state == :queued

    Elixir.Agent.update(gate, fn _ -> true end)
    # Recovery opens readiness as soon as handoff succeeds, without waiting for turns to finish.
    assert_receive {:DOWN, ^monitor, :process, ^recovery, :normal}, 10_000
    refute RuntimeRecovery.pending?()

    assert Repo.get!(Proposal, first.id).state == :running
    assert Repo.get!(Proposal, second.id).state == :running
    assert Repo.get!(Proposal, post_boot_queued.id).state == :queued
    assert is_nil(Repo.get!(Proposal, post_boot_queued.id).metrics["started_at"])

    # Accepted first contender was never replayed; post-boot queued contender was never touched.
    recorded = Elixir.Agent.get(deliveries, & &1)
    assert Enum.count(recorded, &(&1 == first.project_id)) == 1
    assert Enum.count(recorded, &(&1 == second.project_id)) >= 2
    refute post_boot_queued.project_id in recorded

    assert user_messages(first.project) == ["Build a hinged lid"]
    assert user_messages(second.project) == ["Build a hinged lid"]
    assert user_messages(post_boot_queued.project) == []

    for contender <- [first, second] do
      await_ready(contender.project)
      Clay.ProposalCLI.finish(contender.project, contender.backend)
      await_done(contender.project)
    end
  end

  @tag spec: [
         "clay.local_service.recovery",
         "agents.proposals.metrics",
         "agents.proposals.retention"
       ]
  @tag capture_log: true
  test "startup recovery retries a database error inside Agent.deliver_proposal without duplicating chat or leaking a queue slot" do
    {:ok, parent} = Projects.create("Agent handoff DB fault")
    round = Clay.ProposalFixtures.round!(parent, "Add corner gussets")
    [contender | _] = round.proposals
    contender = Repo.update!(Ecto.Changeset.change(contender, state: :queued))

    {RuntimeRecovery, options} = startup()
    booted_at = Keyword.fetch!(options, :booted_at)
    assert DateTime.before?(contender.updated_at, booted_at)

    # Inject a real Postgres error inside Proposals.turn_started (after Chat.append(:user)
    # and Proposals.Queue.admit have already run) with no test hook in production code.
    Repo.query!("""
    CREATE FUNCTION clay_imz_fail_turn_started() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.id = '#{contender.id}'::uuid AND NEW.state = 'running' THEN
        RAISE EXCEPTION 'simulated db failure during proposal dispatch handoff';
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER clay_imz_fail_turn_started_trg
    BEFORE UPDATE ON proposals
    FOR EACH ROW EXECUTE FUNCTION clay_imz_fail_turn_started()
    """)

    Chat.subscribe(contender.project_id)
    recovery = start_supervised!({RuntimeRecovery, Keyword.put(options, :retry_ms, 10)})
    monitor = Process.monitor(recovery)

    # Wait until deliver_proposal has persisted the user message and hit the trigger.
    assert_receive {:chat, %{"kind" => "user", "text" => "Add corner gussets"}}, 10_000
    assert RuntimeRecovery.pending?()
    assert Repo.get!(Proposal, contender.id).state == :queued
    assert is_nil(Repo.get!(Proposal, contender.id).failure)
    assert is_nil(Repo.get!(Proposal, contender.id).metrics["started_at"])
    assert Agent.status(contender.project_id) == :idle

    Repo.query!("DROP TRIGGER clay_imz_fail_turn_started_trg ON proposals")
    Repo.query!("DROP FUNCTION clay_imz_fail_turn_started()")

    assert_receive {:DOWN, ^monitor, :process, ^recovery, :normal}, 10_000
    refute RuntimeRecovery.pending?()

    assert Repo.get!(Proposal, contender.id).state == :running
    assert user_messages(contender.project) == ["Add corner gussets"]

    await_ready(contender.project)
    Clay.ProposalCLI.finish(contender.project, contender.backend)
    await_done(contender.project)
  end

  @tag spec: [
         "clay.local_service.recovery",
         "agents.proposals.metrics",
         "agents.proposals.retention"
       ]
  @tag capture_log: true
  test "startup recovery does not replay a contender accepted into a full proposal queue on retry" do
    {:ok, parent} = Projects.create("Full queue recovery")
    round = Clay.ProposalFixtures.round!(parent, "Make a lid latch")
    [first, second] = round.proposals
    first = Repo.update!(Ecto.Changeset.change(first, state: :queued))
    second = Repo.update!(Ecto.Changeset.change(second, state: :queued))

    {RuntimeRecovery, options} = startup()
    booted_at = Keyword.fetch!(options, :booted_at)
    assert DateTime.before?(first.updated_at, booted_at)
    assert DateTime.before?(second.updated_at, booted_at)

    # Occupy all 8 proposal turn slots so handed-off contenders stay :queued in Agent memory.
    slot_ids = for _ <- 1..8, do: Ecto.UUID.generate()

    for id <- slot_ids do
      assert true == Queue.admit(%{id: id, parent_id: parent.id})
    end

    on_exit(fn ->
      for id <- slot_ids, do: Queue.release(id)
    end)

    caller = self()
    gate = start_supervised!({Elixir.Agent, fn -> false end})
    deliveries = start_supervised!({Elixir.Agent, fn -> [] end}, id: :full_queue_deliveries)

    Application.put_env(:clay, :proposal_recovery_deliver, fn project_id, request, images ->
      Elixir.Agent.update(deliveries, &(&1 ++ [project_id]))

      if project_id == second.project_id and not Elixir.Agent.get(gate, & &1) do
        send(caller, :second_dispatch_error)
        raise DBConnection.ConnectionError, message: "connection dropped while queue is full"
      else
        Agent.deliver_proposal(project_id, request, images)
      end
    end)

    recovery = start_supervised!({RuntimeRecovery, Keyword.put(options, :retry_ms, 5)})
    monitor = Process.monitor(recovery)

    assert_receive :second_dispatch_error, 10_000
    assert RuntimeRecovery.pending?()
    assert Agent.status(first.project_id) == :queued
    refute DateTime.before?(Repo.get!(Proposal, first.id).updated_at, booted_at)

    Elixir.Agent.update(gate, fn _ -> true end)
    assert_receive {:DOWN, ^monitor, :process, ^recovery, :normal}, 10_000
    refute RuntimeRecovery.pending?()

    # First contender was accepted into its agent queue and never replayed on retry.
    recorded = Elixir.Agent.get(deliveries, & &1)
    assert Enum.count(recorded, &(&1 == first.project_id)) == 1
    assert Agent.status(first.project_id) == :queued
    assert Agent.status(second.project_id) == :queued
    assert user_messages(first.project) == ["Make a lid latch"]
    assert user_messages(second.project) == ["Make a lid latch"]

    # Terminate queued agents before releasing slots so they do not launch CLIs on cleanup.
    for contender <- [first, second],
        [{pid, _}] <- [Registry.lookup(Clay.AgentRegistry, contender.project_id)] do
      DynamicSupervisor.terminate_child(Clay.AgentSup, pid)
    end

    for id <- slot_ids, do: Queue.release(id)
    _ = :sys.get_state(Queue)
  end

  def database(caller, gate) do
    unless Elixir.Agent.get(gate, & &1) do
      send(caller, :database_unavailable)
      raise DBConnection.ConnectionError, message: "database unavailable"
    end
  end

  defp startup do
    Enum.find(Clay.Application.children(:control), &match?({RuntimeRecovery, _}, &1))
  end

  defp contender(parent, state, metrics) do
    round = Clay.ProposalFixtures.round!(parent, "A proposal")
    [proposal | _] = round.proposals

    proposal
    |> Ecto.Changeset.change(state: state, metrics: Map.merge(proposal.metrics, metrics))
    |> Repo.update!()
  end

  defp user_messages(project) do
    project
    |> Chat.history()
    |> Enum.filter(&(&1["kind"] == "user"))
    |> Enum.map(& &1["text"])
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
