defmodule Clay.Gateway.TPMBudgetTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Gateway.TPMBudget

  setup do
    clock = start_supervised!({Agent, fn -> 0 end})
    tasks = start_supervised!({Task.Supervisor, name: nil})

    budget =
      start_supervised!(
        {TPMBudget, name: nil, limit: 100, clock: fn -> Agent.get(clock, & &1) end}
      )

    notify_queued(budget)
    %{clock: clock, tasks: tasks, budget: budget}
  end

  # The test gets `{:queued, tokens}` each time `budget` queues a request.
  defp notify_queued(budget) do
    handler = "tpm-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :tpm, :queued],
      fn _, counts, _, {owner, budget} ->
        if self() == budget, do: send(owner, {:queued, counts.tokens})
      end,
      {self(), budget}
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  test "a smaller arrival cannot overtake the head, and rolling expiry releases FIFO waiters",
       c do
    assert :ok = consume(80, c.budget)
    large = Task.Supervisor.async_nolink(c.tasks, fn -> consume(90, c.budget) end)
    assert_receive {:queued, 90}
    small = Task.Supervisor.async_nolink(c.tasks, fn -> consume(10, c.budget) end)
    assert_receive {:queued, 10}
    assert %{used: 80, queued: 2} = TPMBudget.status(c.budget)

    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) - 1 end)
    assert %{used: 80, queued: 2} = TPMBudget.status(c.budget)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) end)
    assert %{used: 100, queued: 0} = TPMBudget.status(c.budget)
    assert :ok = Task.await(large)
    assert :ok = Task.await(small)
  end

  test "expiry uses each admission time rather than resetting a fixed-minute bucket", c do
    assert :ok = consume(60, c.budget)
    Agent.update(c.clock, fn _ -> to_timeout(second: 30) end)
    assert :ok = consume(40, c.budget)
    waiting = Task.Supervisor.async_nolink(c.tasks, fn -> consume(70, c.budget) end)
    assert_receive {:queued, 70}
    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) end)
    assert %{used: 40, queued: 1} = TPMBudget.status(c.budget)
    Agent.update(c.clock, fn _ -> to_timeout(second: 90) end)
    assert %{used: 70, queued: 0} = TPMBudget.status(c.budget)
    assert :ok = Task.await(waiting)
  end

  test "a dead queue head releases its place without consuming tokens", c do
    assert :ok = consume(80, c.budget)
    head = Task.Supervisor.async_nolink(c.tasks, fn -> consume(90, c.budget) end)
    assert_receive {:queued, 90}
    tail = Task.Supervisor.async_nolink(c.tasks, fn -> consume(20, c.budget) end)
    assert_receive {:queued, 20}
    assert nil == Task.shutdown(head, :brutal_kill)
    assert :ok = Task.await(tail)
    assert %{used: 100, queued: 0} = TPMBudget.status(c.budget)
  end

  test "a withdrawn waiter leaves the queue uncharged, the next is granted, and a held grant stays",
       c do
    assert {:ok, held} = TPMBudget.acquire(80, c.budget)
    parent = self()

    cut =
      Task.Supervisor.async_nolink(c.tasks, fn ->
        send(parent, {:waiting, self()})
        TPMBudget.acquire(90, c.budget)
      end)

    assert_receive {:queued, 90}
    next = Task.Supervisor.async_nolink(c.tasks, fn -> TPMBudget.acquire(20, c.budget) end)
    assert_receive {:queued, 20}
    assert_receive {:waiting, owner}

    TPMBudget.withdraw(owner, c.budget)
    assert {:error, :cancelled} = Task.await(cut)
    assert {:ok, _grant} = Task.await(next)
    assert %{used: 100, queued: 0} = TPMBudget.status(c.budget)

    # Withdrawing an owner that holds its grant changes nothing.
    TPMBudget.withdraw(self(), c.budget)
    assert TPMBudget.valid?(held)
    assert %{used: 100, queued: 0} = TPMBudget.status(c.budget)
  end

  test "a withdraw that lands before its owner's acquire cancels that acquire, uncharged", c do
    owner =
      Task.Supervisor.async_nolink(c.tasks, fn ->
        receive do
          :acquire -> TPMBudget.acquire(10, c.budget)
        end
      end)

    TPMBudget.withdraw(owner.pid, c.budget)
    # A call from the same sender is handled after the cast.
    assert %{queued: 0} = TPMBudget.status(c.budget)
    send(owner.pid, :acquire)

    assert {:error, :cancelled} = Task.await(owner)
    assert %{used: 0, queued: 0} = TPMBudget.status(c.budget)
    assert :ok = consume(100, c.budget)
  end

  test "an owner is queued until a grant or a withdraw answers it, and a later withdraw changes nothing",
       c do
    assert {:ok, held} = TPMBudget.acquire(100, c.budget)
    refute TPMBudget.queued?(self(), c.budget)
    granted = owner(c, 10)

    # Not yet asked, then waiting.
    assert TPMBudget.queued?(granted.pid, c.budget)
    send(granted.pid, :acquire)
    assert_receive {:queued, 10}
    assert TPMBudget.queued?(granted.pid, c.budget)

    :ok = TPMBudget.complete(held)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) end)
    assert %{used: 10, queued: 0} = TPMBudget.status(c.budget)
    assert_receive {:acquired, pid, {:ok, grant}} when pid == granted.pid
    refute TPMBudget.queued?(granted.pid, c.budget)
    TPMBudget.withdraw(granted.pid, c.budget)
    assert TPMBudget.valid?(grant)

    cut = owner(c, 100)
    send(cut.pid, :acquire)
    assert_receive {:queued, 100}
    TPMBudget.withdraw(cut.pid, c.budget)
    assert_receive {:acquired, pid, {:error, :cancelled}} when pid == cut.pid
    refute TPMBudget.queued?(cut.pid, c.budget)
    assert %{used: 10, queued: 0} = TPMBudget.status(c.budget)

    for task <- [granted, cut], do: send(task.pid, :finish)
  end

  # Acquires `tokens` once told, reports the answer and stays until :finish.
  defp owner(c, tokens) do
    parent = self()

    Task.Supervisor.async_nolink(c.tasks, fn ->
      receive do
        :acquire -> send(parent, {:acquired, self(), TPMBudget.acquire(tokens, c.budget)})
      end

      await_finish()
    end)
  end

  test "requests larger than the configured limit cannot wait forever", c do
    assert {:error, :request_exceeds_tpm_budget} = TPMBudget.check(101, c.budget)
    assert {:error, :request_exceeds_tpm_budget} = TPMBudget.acquire(101, c.budget)
    assert %{used: 0, queued: 0} = TPMBudget.status(c.budget)
  end

  test "the production timer wakes queued callers without another API call" do
    tasks = start_supervised!({Task.Supervisor, name: nil}, id: :timer_tasks)
    budget = start_supervised!({TPMBudget, name: nil, limit: 100, window: 500}, id: :timer_budget)
    handler = "tpm-timer-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :tpm, :queued],
      fn _, _, _, {owner, budget} ->
        if self() == budget, do: send(owner, :timer_queued)
      end,
      {self(), budget}
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert :ok = consume(100, budget)
    waiting = Task.Supervisor.async_nolink(tasks, fn -> consume(100, budget) end)
    assert_receive :timer_queued
    assert :ok = Task.await(waiting)
  end

  test "startup waits a whole window before forwarding after lost in-memory history", c do
    budget =
      start_supervised!(
        {TPMBudget,
         name: nil,
         limit: 100,
         startup_delay: to_timeout(minute: 1),
         clock: fn -> Agent.get(c.clock, & &1) end},
        id: :startup_budget
      )

    notify_queued(budget)
    waiting = Task.Supervisor.async_nolink(c.tasks, fn -> consume(100, budget) end)
    assert_receive {:queued, 100}
    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) - 1 end)
    assert %{used: 100} = TPMBudget.status(budget)
    assert Task.yield(waiting, 0) == nil
    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) end)
    assert %{used: 100} = TPMBudget.status(budget)
    assert :ok = Task.await(waiting)
  end

  defp consume(tokens, budget) do
    {:ok, grant} = TPMBudget.acquire(tokens, budget)
    :ok = TPMBudget.complete(grant)
  end

  test "a delayed grant stays charged until completion and then for a whole window", c do
    assert {:ok, grant} = TPMBudget.acquire(100, c.budget)
    waiting = Task.Supervisor.async_nolink(c.tasks, fn -> consume(100, c.budget) end)
    assert_receive {:queued, 100}
    Agent.update(c.clock, fn _ -> to_timeout(minute: 10) end)
    assert %{used: 100, queued: 1} = TPMBudget.status(c.budget)
    assert TPMBudget.valid?(grant)
    assert :ok = TPMBudget.complete(grant)
    refute TPMBudget.valid?(grant)
    assert :ok = TPMBudget.complete(grant)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 11) - 1 end)
    assert %{used: 100, queued: 1} = TPMBudget.status(c.budget)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 11) end)
    assert %{used: 100, queued: 0} = TPMBudget.status(c.budget)
    assert :ok = Task.await(waiting)
  end

  test "a replacement budget cannot validate or complete a previous generation's grant", c do
    assert {:ok, grant} = TPMBudget.acquire(100, c.budget)
    monitor = Process.monitor(c.budget)
    Process.exit(c.budget, :kill)
    assert_receive {:DOWN, ^monitor, :process, _, :killed}
    replacement = start_supervised!({TPMBudget, name: nil, limit: 100}, id: :replacement)
    refute TPMBudget.valid?(grant)
    assert {:error, :budget_unavailable} = TPMBudget.complete(grant)
    assert %{used: 0, queued: 0} = TPMBudget.status(replacement)
  end

  test "recovery holds all capacity until the last surviving task exits plus a full window", c do
    first = Task.Supervisor.async_nolink(c.tasks, &await_finish/0)
    last = Task.Supervisor.async_nolink(c.tasks, &await_finish/0)

    waiting =
      Task.Supervisor.async_nolink(c.tasks, fn ->
        receive do
          {:budget, budget} -> consume(100, budget)
        end
      end)

    budget =
      start_supervised!(
        {TPMBudget,
         name: nil,
         limit: 100,
         stream_supervisor: c.tasks,
         startup_delay: to_timeout(minute: 1),
         clock: fn -> Agent.get(c.clock, & &1) end},
        id: :recovering_budget
      )

    handler = "tpm-recovery-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:clay, :gateway, :tpm, :queued], [:clay, :gateway, :tpm, :recovered]],
      fn event, _, _, {owner, budget} ->
        if self() == budget, do: send(owner, {:recovery_event, List.last(event)})
      end,
      {self(), budget}
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    send(waiting.pid, {:budget, budget})
    assert_receive {:recovery_event, :queued}
    send(first.pid, :finish)
    assert :ok = Task.await(first)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 5) end)
    assert %{used: 100} = TPMBudget.status(budget)
    send(last.pid, :finish)
    assert :ok = Task.await(last)
    assert_receive {:recovery_event, :recovered}
    Agent.update(c.clock, fn _ -> to_timeout(minute: 6) - 1 end)
    assert %{used: 100, queued: 1} = TPMBudget.status(budget)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 6) end)
    assert %{used: 100, queued: 0} = TPMBudget.status(budget)
    assert :ok = Task.await(waiting)
  end

  test "recovery includes an upstream task started after restart whose owner has exited", c do
    parent = self()

    owner =
      Task.Supervisor.async_nolink(c.tasks, fn ->
        receive do
          :dispatch ->
            {:ok, upstream} = Task.Supervisor.start_child(c.tasks, &await_finish/0)
            send(parent, {:surviving_upstream, upstream})
        end
      end)

    budget =
      start_supervised!(
        {TPMBudget,
         name: nil,
         limit: 100,
         stream_supervisor: c.tasks,
         clock: fn -> Agent.get(c.clock, & &1) end},
        id: :orphan_recovery_budget
      )

    handler = "tpm-upstream-recovery-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :tpm, :recovered],
      fn _, _, _, {parent, budget} ->
        if self() == budget, do: send(parent, :upstream_recovered)
      end,
      {self(), budget}
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    send(owner.pid, :dispatch)
    assert_receive {:surviving_upstream, upstream}
    Task.await(owner)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 5) end)
    assert %{used: 100} = TPMBudget.status(budget)
    refute_received :upstream_recovered
    monitor = Process.monitor(upstream)
    send(upstream, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^upstream, :normal}
    assert_receive :upstream_recovered
    Agent.update(c.clock, fn _ -> to_timeout(minute: 6) - 1 end)
    assert %{used: 100} = TPMBudget.status(budget)
    Agent.update(c.clock, fn _ -> to_timeout(minute: 6) end)
    assert %{used: 0} = TPMBudget.status(budget)
  end

  # Its withdraw lands before it asks, as when a cut follows a budget restart.
  test "a surviving owner withdrawn before it asks stops blocking recovery when it asks", c do
    parent = self()

    owner =
      Task.Supervisor.async_nolink(c.tasks, fn ->
        receive do
          {:acquire, budget} -> send(parent, {:acquired, TPMBudget.acquire(10, budget)})
        end

        await_finish()
      end)

    budget =
      start_supervised!(
        {TPMBudget,
         name: nil,
         limit: 100,
         stream_supervisor: c.tasks,
         clock: fn -> Agent.get(c.clock, & &1) end},
        id: :withdrawn_recovery_budget
      )

    handler = "tpm-withdrawn-recovery-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :tpm, :recovered],
      fn _, _, _, {parent, budget} ->
        if self() == budget, do: send(parent, :withdrawn_recovered)
      end,
      {self(), budget}
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    TPMBudget.withdraw(owner.pid, budget)
    send(owner.pid, {:acquire, budget})
    assert_receive {:acquired, {:error, :cancelled}}
    assert_receive :withdrawn_recovered
    Agent.update(c.clock, fn _ -> to_timeout(minute: 1) end)
    assert %{used: 0} = TPMBudget.status(budget)
    send(owner.pid, :finish)
    assert :ok = Task.await(owner)
  end

  # The budget before it granted the survivor or refused it when it went, so a
  # cut draws no withdrawal for it and leaves nothing remembered.
  test "an owner that outlived a restart without asking again is not queued", c do
    survivor = Task.Supervisor.async_nolink(c.tasks, &await_finish/0)

    budget =
      start_supervised!(
        {TPMBudget, name: nil, limit: 100, stream_supervisor: c.tasks},
        id: :restarted_budget
      )

    refute TPMBudget.queued?(survivor.pid, budget)
    newcomer = Task.Supervisor.async_nolink(c.tasks, &await_finish/0)
    assert TPMBudget.queued?(newcomer.pid, budget)

    for task <- [survivor, newcomer] do
      send(task.pid, :finish)
      assert :ok = Task.await(task)
    end
  end

  defp await_finish do
    receive do
      :finish -> :ok
    end
  end
end
