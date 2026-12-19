defmodule Clay.Downloads.PreparationTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  alias Clay.Downloads.Preparation

  setup do
    budget =
      start_supervised!(
        {Preparation,
         name: nil,
         max_bytes: 10,
         max_jobs: 2,
         max_fetch_jobs: 2,
         max_fetch_per_tenant: 2,
         max_pending: 2}
      )

    requests = start_supervised!({Task.Supervisor, name: nil})
    %{budget: budget, requests: requests}
  end

  test "byte, tenant and job limits reject work before its callback runs", context do
    first = hold(context, "tenant-a", 6)
    assert_receive {:reading, worker_a}
    rejected = fn -> flunk("rejected preparation must not read") end
    assert {:error, :busy} = Preparation.run("tenant-b", 5, rejected, context.budget)
    assert {:error, :busy} = Preparation.run("tenant-a", 1, rejected, context.budget)

    second = hold(context, "tenant-b", 3)
    assert_receive {:reading, worker_b}
    assert {:error, :busy} = Preparation.run("tenant-c", 1, rejected, context.budget)

    for {request, worker} <- [{first, worker_a}, {second, worker_b}] do
      monitor = Process.monitor(worker)
      send(worker, :release)
      assert Task.await(request) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
    end

    assert :ok = Preparation.run("tenant-a", 10, fn -> :ok end, context.budget)
  end

  test "worker death frees admission after its buffers are gone", context do
    request = hold(context, "tenant", 10)
    assert_receive {:reading, worker}
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert Task.await(request) == {:error, :preparation_failed}
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert :ok = Preparation.run("tenant", 10, fn -> :ok end, context.budget)
  end

  test "caller termination cancels its file worker", context do
    request = hold(context, "tenant", 10)
    assert_receive {:reading, worker}
    monitor = monitor_worker(worker)
    assert Task.shutdown(request, :brutal_kill) == nil
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    _ = :sys.get_state(context.budget)
    assert :ok = Preparation.run("tenant", 10, fn -> :ok end, context.budget)
  end

  test "budget failure kills admitted workers and replacement admission works", context do
    request = hold(context, "tenant", 10)
    assert_receive {:reading, worker}
    monitor = monitor_worker(worker)
    Process.exit(context.budget, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert {:exit, {:killed, {GenServer, :call, _}}} = Task.await(request)

    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    assert :ok = Supervisor.terminate_child(supervisor, Preparation)
    assert {:ok, replacement} = Supervisor.restart_child(supervisor, Preparation)
    assert :ok = Preparation.run("tenant", 10, fn -> :ok end, replacement)
  end

  test "fetches share the byte budget, run alongside downloads and drain a bounded queue",
       context do
    download = hold(context, "tenant", 6)
    assert_receive {:reading, download_worker}
    first = hold(context, "tenant", 2, :fetch)
    assert_receive {:reading, worker_a}
    second = hold(context, "tenant", 2, :fetch)
    assert_receive {:reading, worker_b}
    queued_a = queued(context, "tenant", 1)
    queued_b = queued(context, "other-tenant", 1)
    rejected = fn -> flunk("rejected preparation must not read") end

    assert {:error, :busy} = Preparation.run("third", 1, rejected, context.budget, :fetch)
    assert {:error, :busy} = Preparation.run("third", 11, rejected, context.budget, :fetch)
    refute_receive {:reading, _}

    send(worker_a, :release)
    assert Task.await(first) == :ok
    assert_receive {:reading, queued_worker_a}
    refute_receive {:reading, _}
    send(worker_b, :release)
    assert Task.await(second) == :ok
    assert_receive {:reading, queued_worker_b}

    for {request, worker} <- [
          {download, download_worker},
          {queued_a, queued_worker_a},
          {queued_b, queued_worker_b}
        ] do
      send(worker, :release)
      assert Task.await(request) == :ok
    end
  end

  test "queued fetches release capacity when their caller exits", context do
    download = hold(context, "tenant", 10)
    assert_receive {:reading, download_worker}
    cancelled = queued(context, "tenant", 1)
    queued_a = queued(context, "tenant", 1)
    trace = :trace.session_create(:fetch_cancel, self(), [])
    :trace.process(trace, context.budget, true, [:receive])

    try do
      assert Task.shutdown(cancelled, :brutal_kill) == nil
      budget = context.budget
      pid = cancelled.pid
      assert_receive {:trace, ^budget, :receive, {:DOWN, _, :process, ^pid, _}}
      _ = :sys.get_state(budget)
    after
      :trace.session_destroy(trace)
    end

    queued_b = queued(context, "tenant", 1)
    refute_receive {:reading, _}

    send(download_worker, :release)
    assert Task.await(download) == :ok
    assert_receive {:reading, worker_a}
    assert_receive {:reading, worker_b}

    for worker <- [worker_a, worker_b], do: send(worker, :release)
    assert Task.await(queued_a) == :ok
    assert Task.await(queued_b) == :ok
    refute_receive {:reading, _}
  end

  test "a tenant's queued fetch does not block another tenant's free slot", context do
    budget =
      start_supervised!(
        {Preparation, name: nil, max_bytes: 10, max_fetch_jobs: 2, max_fetch_per_tenant: 1},
        id: :tenant_fetch_limit
      )

    context = %{context | budget: budget}
    first = hold(context, "tenant", 1, :fetch)
    assert_receive {:reading, worker_a}
    waiting = queued(context, "tenant", 1)
    other = hold(context, "other-tenant", 1, :fetch)
    assert_receive {:reading, worker_b}
    refute_receive {:reading, _}
    send(worker_b, :release)
    assert Task.await(other) == :ok
    refute_receive {:reading, _}
    send(worker_a, :release)
    assert Task.await(first) == :ok
    assert_receive {:reading, waiting_worker}
    send(waiting_worker, :release)
    assert Task.await(waiting) == :ok
  end

  test "fetch deadlines cover waiting and free queue capacity", context do
    budget =
      start_supervised!(
        {Preparation, name: nil, max_bytes: 10, max_fetch_jobs: 0, max_pending: 1, timeout: 20},
        id: :fetch_timeout
      )

    context = %{context | budget: budget}
    request = queued(context, "tenant", 1)
    assert Task.await(request) == {:error, :preparation_failed}
    next = queued(context, "tenant", 1)
    assert Task.await(next) == {:error, :preparation_failed}
    refute_receive {:reading, _}
    assert :ok = Preparation.run("tenant", 10, fn -> :ok end, budget)
  end

  defp queued(context, tenant, bytes) do
    trace = :trace.session_create(:queued_fetch, self(), [])
    :trace.process(trace, context.budget, true, [:receive])

    try do
      request = hold(context, tenant, bytes, :fetch)
      pid = request.pid
      budget = context.budget
      assert_receive {:trace, ^budget, :receive, {:"$gen_call", {^pid, _}, _}}
      _ = :sys.get_state(budget)
      request
    after
      :trace.session_destroy(trace)
    end
  end

  # A monitor is a signal, and a kill sent elsewhere can reach the worker first
  # by way of its budget or caller, leaving only a :noproc DOWN. Reading the
  # worker's monitors is a later signal on the same path, so it waits for it.
  defp monitor_worker(worker) do
    monitor = Process.monitor(worker)
    {:monitored_by, watchers} = Process.info(worker, :monitored_by)
    assert self() in watchers
    monitor
  end

  # A caller's exit comes back as a value: a crashing task logs a report
  # before it exits, and under load that alone outlasts a receive window.
  defp hold(context, tenant, bytes, mode \\ :download) do
    parent = self()

    Task.Supervisor.async_nolink(context.requests, fn ->
      read = fn ->
        send(parent, {:reading, self()})

        receive do
          :release -> :ok
        end
      end

      try do
        Preparation.run(tenant, bytes, read, context.budget, mode)
      catch
        :exit, reason -> {:exit, reason}
      end
    end)
  end
end
