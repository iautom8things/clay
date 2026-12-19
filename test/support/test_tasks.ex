defmodule Clay.TestTasks do
  @moduledoc false

  @doc """
  Deletes a test's workspace or project folder after `Clay.History.settle/1`
  waits, up to its timeout, for pictures still drawing under `Clay.ThumbSup`
  and for queued reel cues. A late picture or cue would otherwise recreate
  part of the folder while `File.rm_rf!/1` walks it, and the delete fails. It
  does not wait for renders, restores or agent turns under `Clay.TaskSup` or
  `Clay.AgentSup`.
  """
  def settle_and_rm_rf!(path) do
    :ok = Clay.History.settle()
    File.rm_rf!(path)
  end

  def snapshot do
    Map.new([Clay.TaskSup, Clay.ThumbSup, Clay.AgentSup], &{&1, Task.Supervisor.children(&1)})
  end

  # A killed pick can enqueue recovery through Queue's monitor. Drain Queue
  # after each sweep before deciding that all of this test's tasks are gone.
  def cleanup(before, port_info \\ &Port.info/2) do
    for pid <- Task.Supervisor.children(Clay.AgentSup) -- before[Clay.AgentSup],
        do: DynamicSupervisor.terminate_child(Clay.AgentSup, pid)

    _ = :sys.get_state(Clay.Proposals.Queue)
    tasks = Task.Supervisor.children(Clay.TaskSup) -- before[Clay.TaskSup]

    commands = command_pids(tasks, port_info)
    settle_tasks(Clay.TaskSup, tasks)
    :ok = Clay.Process.await_exit(commands, 5_000)

    Clay.History.settle()
    thumbnails = Task.Supervisor.children(Clay.ThumbSup) -- before[Clay.ThumbSup]
    commands = command_pids(thumbnails, port_info)

    for pid <- thumbnails,
        do: Task.Supervisor.terminate_child(Clay.ThumbSup, pid)

    :ok = Clay.Process.await_exit(commands, 5_000)
    _ = :sys.get_state(Clay.Proposals.Queue)

    if Task.Supervisor.children(Clay.AgentSup) -- before[Clay.AgentSup] != [] or
         Task.Supervisor.children(Clay.TaskSup) -- before[Clay.TaskSup] != [] or
         Task.Supervisor.children(Clay.ThumbSup) -- before[Clay.ThumbSup] != [] do
      cleanup(before, port_info)
    end
  end

  defp settle_tasks(supervisor, tasks) do
    deadline = System.monotonic_time(:millisecond) + 30_000

    for pid <- tasks do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          Task.Supervisor.terminate_child(supervisor, pid)
          receive do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok)
      end
    end
  end

  defp command_pids(tasks, port_info) do
    for pid <- tasks,
        {:links, links} <- [Process.info(pid, :links)],
        port <- links,
        is_port(port),
        {:os_pid, os_pid} <- [port_info.(port, :os_pid)],
        is_integer(os_pid) and os_pid > 0,
        do: os_pid
  end

  def await_state(pid, ready?, timeout \\ 5_000) do
    pid = if is_atom(pid), do: Process.whereis(pid), else: pid
    :erlang.trace(pid, true, [:receive])

    try do
      await_state_until(pid, ready?, System.monotonic_time(:millisecond) + timeout)
    after
      :erlang.trace(pid, false, [:receive])
    end
  end

  defp await_state_until(pid, ready?, deadline) do
    unless ready?.(:sys.get_state(pid)) do
      receive do
        {:trace, ^pid, :receive, message}
        when not (is_tuple(message) and elem(message, 0) == :system) ->
          await_state_until(pid, ready?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise ExUnit.AssertionError, message: "Process did not reach the expected state"
      end
    end
  end

  # Model a restarted control process: its in-memory writer monitor is gone,
  # and only the test's explicit durable recovery owns the interrupted pick.
  def forget_pick(id) do
    :sys.replace_state(Clay.Proposals.Queue, fn state ->
      picks =
        Map.reject(state.picks, fn {ref, round_id} ->
          if round_id == id, do: Process.demonitor(ref, [:flush])
          round_id == id
        end)

      %{state | picks: picks}
    end)

    :ok
  end
end
