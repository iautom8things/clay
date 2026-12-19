defmodule Clay.Runner.Settle do
  @moduledoc """
  The end of a hosted turn on the worker, after Codex exits and before the
  checkpoint is packed. Control
  never renders, so what its mirror of the project shows is made here:

    1. `Clay.Assembly.render/2` with views. A SCAD error still finishes it,
       and the manifest carries that object's error.
    2. A History revision labelled with the first sentence of the turn's
       last reply, as a local turn saves one. Its thumbnail is the fresh
       `views.png`, or one drawn in the background, which is waited for.
    3. The project card, `.clay/out/card.png` (`Clay.Thumbnails.draw/1`).

  All three share one deadline. When it passes, or a step crashes, the work
  is killed with whatever it was drawing, the commands it started are waited
  out, and a manifest the render didn't get to rewrite is deleted: Assembly
  writes it only once every object has rendered, so the last turn's would
  show stale geometry and no error.
  """

  require Logger

  alias Clay.{Assembly, History, Project, Thumbnails}

  @doc "Settles `project` within `timeout` ms. `reply` is the turn's last agent text."
  @spec run(Project.t(), String.t() | nil, timeout()) :: :ok | {:error, term()}
  def run(%Project{} = project, reply, timeout) do
    manifest = Assembly.manifest_path(project)
    before = written(manifest)
    task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> steps(project, reply, timeout) end)
    yielded = Task.yield(task, timeout)
    open = Clay.Process.os_pids()

    case yielded || Task.shutdown(task, :brutal_kill) do
      {:ok, :ok} ->
        :ok

      result ->
        stop(open)
        if written(manifest) == before, do: File.rm(manifest)
        reason = if result, do: elem(result, 1), else: :timeout
        Logger.warning(%{event: :worker_settle_cut, reason: inspect(reason)})
        {:error, reason}
    end
  end

  defp steps(project, reply, timeout) do
    Assembly.render(project, views: true, broadcast: false)
    History.checkpoint(project, History.first_sentence(reply), "agent")
    Thumbnails.draw(project)
    History.settle(timeout)
    :ok
  end

  # Nothing may still write while the project is packed. Killing the work
  # and the thumbnails it left drawing closes the ports of their commands,
  # whose supervisors take up to a second more to stop them, so the commands
  # open before the kills are waited on after.
  defp stop(open) do
    History.stop_thumbnails()
    Clay.Process.await_exit(open, to_timeout(second: 5))
  end

  defp written(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime, size: size, inode: inode}} -> {mtime, size, inode}
      {:error, _} -> nil
    end
  end
end
