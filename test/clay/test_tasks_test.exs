defmodule Clay.TestTasksTest do
  # shared: cleanup snapshots and stops children of application supervisors
  use Clay.TestCase, async: false
  @moduletag area: :runner

  alias Clay.TestTasks

  test "cleanup ignores nonpositive and missing OS pids on linked ports" do
    for invalid <- [0, -1, :undefined] do
      before = TestTasks.snapshot()
      owner = self()

      # Cleanup owns children of the app supervisors, rather than the test supervisor.
      {:ok, task} =
        Task.Supervisor.start_child(Clay.TaskSup, fn ->
          {:ok, socket} =
            :gen_tcp.listen(0, inet_backend: :inet, active: false, ip: {127, 0, 0, 1})

          send(owner, {:port_ready, self(), socket})
          receive do: (:finish -> :ok)
          :gen_tcp.close(socket)
        end)

      ref = Process.monitor(task)
      assert_receive {:port_ready, ^task, socket}
      assert is_port(socket)

      # Driver port metadata varies by runtime. Release the task only after collection.
      TestTasks.cleanup(before, fn ^socket, :os_pid ->
        send(task, :finish)
        {:os_pid, invalid}
      end)

      assert_receive {:DOWN, ^ref, :process, ^task, reason}
      assert reason in [:normal, :shutdown]
      assert Port.info(socket) == nil
    end
  end

  @tag :integration
  test "cleanup still waits for a positive OS pid that remains alive" do
    before = TestTasks.snapshot()
    owner = self()
    os_pid = System.pid() |> String.to_integer()

    {:ok, task} =
      Task.Supervisor.start_child(Clay.TaskSup, fn ->
        {:ok, socket} =
          :gen_tcp.listen(0, inet_backend: :inet, active: false, ip: {127, 0, 0, 1})

        send(owner, {:port_ready, self(), socket})
        receive do: (:finish -> :ok)
        :gen_tcp.close(socket)
      end)

    ref = Process.monitor(task)
    assert_receive {:port_ready, ^task, socket}

    failure =
      assert_raise MatchError, ~r/\{:error, \[#{os_pid}\]\}/, fn ->
        TestTasks.cleanup(before, fn ^socket, :os_pid ->
          send(task, :finish)
          {:os_pid, os_pid}
        end)
      end

    assert failure.term == {:error, [os_pid]}
    assert_receive {:DOWN, ^ref, :process, ^task, :normal}
    assert Port.info(socket) == nil
  end

  test "cleanup removes this test's AgentSup children and preserves the snapshot" do
    # Deliberately use the app supervisor to exercise the cleanup owner.
    {:ok, existing} = DynamicSupervisor.start_child(Clay.AgentSup, {Agent, fn -> :existing end})
    before = TestTasks.snapshot()
    {:ok, added} = DynamicSupervisor.start_child(Clay.AgentSup, {Agent, fn -> :added end})
    ref = Process.monitor(added)
    TestTasks.cleanup(before)
    assert_receive {:DOWN, ^ref, :process, ^added, :shutdown}, 5_000
    assert Agent.get(existing, & &1) == :existing
    assert :ok = DynamicSupervisor.terminate_child(Clay.AgentSup, existing)
  end
end
