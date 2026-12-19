defmodule Clay.Thumbnails do
  @moduledoc """
  Keeps every project's card picture on the projects page current: one iso
  view with no legend, `.clay/out/card.png`. `ensure_cards/1` queues the
  projects whose card is missing or older than their .scad files, scene or
  rendered objects. They render two at a time under `Clay.ThumbSup`, and each
  one that finishes, drawn or not, refreshes its row's card
  (`Clay.Projects.refresh_card/1`) and is broadcast as `{:thumb, project_id}`
  on the tenant's `topic/1`.

  A project that fails to render, or has nothing to draw, is left alone
  until its files change, so a broken design isn't retried on every visit.

  Hosted control renders nothing: a hosted project's card is drawn by the
  worker at the end of each turn (`draw/1`, from `Clay.Runner.Settle`) and
  mirrored with the checkpoint, so `ensure_cards/1` does nothing there.
  """

  use GenServer

  alias Clay.{Assembly, Project, Projects, Scene}
  alias Clay.Projects.Card

  @concurrency 2

  def topic(tenant_id), do: "projects:#{tenant_id}"

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Queues the projects whose stored card says their picture is missing or stale
  (`Clay.Projects.Card.stale_thumb?/1`). The server loads them and checks
  their files, so the caller reads none.
  """
  def ensure_cards(records) do
    ids = for record <- records, Card.stale_thumb?(Card.current(record.card)), do: record.id

    unless Clay.Hosted.enabled?() or ids == [],
      do: GenServer.cast(__MODULE__, {:ensure_ids, ids})

    :ok
  end

  @doc "The UUIDs queued or drawing now."
  def pending, do: GenServer.call(__MODULE__, :pending)

  @doc """
  Drops `project_or_id` from the thumbnail queue and stops any running card
  render for it, waiting for its task and external command processes to exit.
  """
  @spec cancel(Project.t() | String.t()) :: :ok
  def cancel(%Project{} = project), do: cancel(Project.key(project))

  def cancel(key) when is_binary(key) do
    case GenServer.call(__MODULE__, {:cancel, key}) do
      {:running, pid} -> stop_task(pid)
      :ok -> :ok
    end
  catch
    :exit, {:noproc, _} -> :ok
  end

  @doc "Whether the project's thumbnail is missing or older than what it shows."
  def stale?(%Project{} = project) do
    case mtime(path(project)) do
      nil -> sources(project) != []
      drawn -> Enum.any?(sources(project), &(mtime(&1) > drawn))
    end
  end

  @impl GenServer
  def init(:ok),
    do: {:ok, %{queue: :queue.new(), queued: MapSet.new(), running: %{}, failed: %{}}}

  @impl GenServer
  def handle_call(:pending, _from, state), do: {:reply, state.queued, state}

  def handle_call({:cancel, key}, _from, state) do
    queue = :queue.filter(fn project -> Project.key(project) != key end, state.queue)
    queued = MapSet.delete(state.queued, key)
    failed = Map.delete(state.failed, key)

    case Enum.find(state.running, fn {_ref, {project, _pid}} -> Project.key(project) == key end) do
      {ref, {_project, pid}} ->
        Process.demonitor(ref, [:flush])
        running = Map.delete(state.running, ref)

        state =
          start_next(%{
            state
            | queue: queue,
              queued: queued,
              running: running,
              failed: failed
          })

        {:reply, {:running, pid}, state}

      nil ->
        {:reply, :ok, %{state | queue: queue, queued: queued, failed: failed}}
    end
  end

  @impl GenServer
  def handle_cast({:ensure_ids, ids}, state) do
    projects =
      for id <- ids,
          not MapSet.member?(state.queued, id),
          {:ok, project} <- [Projects.get(id)],
          stale?(project),
          do: project

    handle_cast({:ensure, projects}, state)
  end

  def handle_cast({:ensure, projects}, state) do
    state =
      projects
      |> Enum.reject(&(MapSet.member?(state.queued, Clay.Project.key(&1)) or failed?(state, &1)))
      |> Enum.reduce(state, fn project, acc ->
        %{
          acc
          | queue: :queue.in(project, acc.queue),
            queued: MapSet.put(acc.queued, Clay.Project.key(project))
        }
      end)

    {:noreply, start_next(state)}
  end

  @impl GenServer
  def handle_info({ref, result}, %{running: running} = state) when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    {{project, _pid}, running} = Map.pop(running, ref)

    state = %{
      state
      | running: running,
        queued: MapSet.delete(state.queued, Clay.Project.key(project))
    }

    state =
      case result do
        :ok ->
          %{state | failed: Map.delete(state.failed, Clay.Project.key(project))}

        :error ->
          %{
            state
            | failed: Map.put(state.failed, Clay.Project.key(project), fingerprint(project))
          }
      end

    Phoenix.PubSub.broadcast(
      Clay.PubSub,
      topic(project.tenant_id),
      {:thumb, Clay.Project.key(project)}
    )

    {:noreply, start_next(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    {{project, _pid}, running} = Map.pop(running, ref)

    Phoenix.PubSub.broadcast(
      Clay.PubSub,
      topic(project.tenant_id),
      {:thumb, Clay.Project.key(project)}
    )

    {:noreply,
     start_next(%{
       state
       | running: running,
         queued: MapSet.delete(state.queued, Clay.Project.key(project)),
         failed: Map.put(state.failed, Clay.Project.key(project), fingerprint(project))
     })}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp start_next(state) do
    with true <- map_size(state.running) < @concurrency,
         {{:value, project}, queue} <- :queue.out(state.queue) do
      task = Task.Supervisor.async_nolink(Clay.ThumbSup, fn -> draw_card(project) end)

      start_next(%{
        state
        | queue: queue,
          running: Map.put(state.running, task.ref, {project, task.pid})
      })
    else
      _ -> state
    end
  end

  defp stop_task(pid) when is_pid(pid) do
    thumb_sup = Process.whereis(Clay.ThumbSup)
    {descendants, os_pids} = task_tree(pid, thumb_sup)
    refs = Enum.map([pid | descendants], &Process.monitor/1)

    _ = Task.Supervisor.terminate_child(Clay.ThumbSup, pid)

    for ref <- refs do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 -> Process.demonitor(ref, [:flush])
      end
    end

    _ = Clay.Process.await_exit(os_pids, 5_000)
    :ok
  end

  defp task_tree(root, thumb_sup),
    do: walk_links([root], MapSet.new([root]), thumb_sup, [], [])

  defp walk_links([], _visited, _thumb_sup, descendants, os_pids),
    do: {descendants, Enum.uniq(os_pids)}

  defp walk_links([pid | rest], visited, thumb_sup, descendants, os_pids) do
    links =
      case Process.info(pid, :links) do
        {:links, list} -> list
        _ -> []
      end

    {more, visited, descendants, os_pids} =
      Enum.reduce(links, {[], visited, descendants, os_pids}, fn
        port, {more, visited, descendants, os_pids} when is_port(port) ->
          case Port.info(port, :os_pid) do
            {:os_pid, os_pid} when is_integer(os_pid) and os_pid > 0 ->
              {more, visited, descendants, [os_pid | os_pids]}

            _ ->
              {more, visited, descendants, os_pids}
          end

        linked, {more, visited, descendants, os_pids} when is_pid(linked) ->
          if linked == thumb_sup or MapSet.member?(visited, linked) or
               not descendant_of?(linked, visited) do
            {more, visited, descendants, os_pids}
          else
            {[linked | more], MapSet.put(visited, linked), [linked | descendants], os_pids}
          end

        _, acc ->
          acc
      end)

    walk_links(more ++ rest, visited, thumb_sup, descendants, os_pids)
  end

  defp descendant_of?(pid, visited) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        dict
        |> Keyword.get(:"$ancestors", [])
        |> Enum.any?(&MapSet.member?(visited, &1))

      _ ->
        false
    end
  end

  @doc """
  Draws the card picture from the last render, rendering what changed
  first. Returns `:error` when the project doesn't render or has nothing to
  draw.
  """
  @spec draw(Project.t()) :: :ok | :error
  def draw(project) do
    with true <- File.dir?(project.dir),
         {:ok, _} <- Assembly.render(project, views: false, broadcast: false),
         true <- File.dir?(project.dir),
         %{"objects" => [_ | _]} <- Assembly.manifest(project),
         {:ok, _png} <-
           Assembly.look(project,
             out: path(project),
             views: [
               %{"title" => "", "azimuth" => -60, "elevation" => 30, "fit" => framed(project)}
             ],
             size: 640,
             legend: false
           ) do
      :ok
    else
      _ -> :error
    end
  end

  # The card's row learns the new picture, or the failed draw's sources.
  defp draw_card(project) do
    result = draw(project)
    if File.dir?(project.dir), do: Projects.refresh_card(project)
    result
  end

  # Frame what gets printed and what it holds; a wall or rail stays in the
  # background instead of filling the card.
  defp framed(project) do
    case for o <- Scene.load(project).objects, o.role in ~w(part fixture), o.visible, do: o.id do
      [] -> "all"
      ids -> ids
    end
  end

  @doc "The card picture's path."
  def path(project), do: Project.path(project, "out/card.png")

  defp failed?(state, project),
    do: Map.get(state.failed, Clay.Project.key(project)) == fingerprint(project)

  defp fingerprint(project),
    do: project |> sources() |> Enum.map(&mtime/1) |> Enum.max(fn -> 0 end)

  @doc "The newest mtime of what the card picture shows, or `nil` with nothing to draw."
  def sources_mtime(project) do
    case sources(project) do
      [] -> nil
      sources -> sources |> Enum.map(&mtime/1) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> 0 end)
    end
  end

  defp sources(%Project{dir: dir} = project) do
    Path.wildcard(Path.join(dir, "*.scad")) ++
      Enum.filter([Project.path(project, "scene.json")], &File.exists?/1) ++
      Path.wildcard(Project.path(project, "out/objects/*.stl"))
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      _ -> nil
    end
  end
end
