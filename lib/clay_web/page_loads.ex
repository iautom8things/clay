defmodule ClayWeb.PageLoads do
  @max 2
  @max_waiting 8

  @moduledoc """
  Hosted, how many pages that read project files an account loads at once on
  control: project pages, and the projects page. The projects page now draws
  its cards from the project rows (`Clay.Projects.Card`) and reads no project
  files, but its loads still count.

  Their mounts run once for the dead render and once for the connected
  mount: at the mirror's caps one project page load grows the VM by up to
  about 190 MB while it runs, and one of the projects page with ten projects
  grew it by about 55 MB while its cards read every manifest. Nothing else
  bounds how many run at once: concurrent requests, or "Open here" followed
  by a join on a fresh socket, again and again, since the page "Open here"
  closes stops counting while it may still be mounting. So an account runs
  at most #{@max} at once, and up to #{@max_waiting} more wait their turn,
  enough for a browser restoring a window of tabs. One past those is refused
  at once, since a waiter whose client went away stays in line: its process
  doesn't see the socket close while it waits. A tab's dead render and
  connected mount come one after the other, so a tab never waits on itself.
  A load collects its process before its slot frees, which drops its
  mount's garbage: four fresh project pages at the caps hold about 200 MB
  rather than 300 MB. That is still about twice what they hold once they
  hibernate, since `handle_params` and the first render run after the
  collection. The projects page reads its cards again only with a slot
  free now (`run_now/2`): waiting would freeze it. Local Clay counts
  nothing.

  One user has one tenant (`users.tenant_id` is unique), so the count is the
  tenant's.
  """
  use GenServer
  use ClayWeb, :verified_routes

  @doc "The most page loads an account runs at once."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc "The most page loads an account has waiting for one of its slots."
  @spec max_waiting() :: pos_integer()
  def max_waiting, do: @max_waiting

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Runs `fun` as one of the tenant's page loads, first waiting for one of
  the others to finish when #{@max} are running, or `{:error, :busy}`
  without running it when #{@max_waiting} are already waiting.
  """
  @spec run(Ecto.UUID.t(), (-> result)) :: {:ok, result} | {:error, :busy} when result: var
  def run(tenant_id, fun), do: run(tenant_id, fun, :wait)

  @doc """
  Runs `fun` as one of the tenant's page loads only when a slot is free now,
  else `{:error, :busy}` at once, without taking a place in line.
  """
  @spec run_now(Ecto.UUID.t(), (-> result)) :: {:ok, result} | {:error, :busy} when result: var
  def run_now(tenant_id, fun), do: run(tenant_id, fun, :now)

  defp run(tenant_id, fun, mode) do
    if Clay.Hosted.enabled?() do
      with {:ok, ref} <- GenServer.call(__MODULE__, {:start, tenant_id, mode}, :infinity) do
        try do
          {:ok, fun.()}
        after
          :erlang.garbage_collect()
          GenServer.cast(__MODULE__, {:done, ref})
        end
      end
    else
      {:ok, fun.()}
    end
  end

  @doc """
  Mounts a page with `fun` as one of its account's page loads, or, with the
  account's line full, sends it to `/page-loads`, which offers `return_to`
  again.
  """
  @spec mount(Phoenix.LiveView.Socket.t(), String.t(), (-> result)) ::
          result | {:ok, Phoenix.LiveView.Socket.t()}
        when result: var
  def mount(socket, return_to, fun) do
    case run(socket.assigns.current_scope.tenant_id, fun) do
      {:ok, mounted} ->
        mounted

      {:error, :busy} ->
        {:ok, Phoenix.LiveView.redirect(socket, to: ~p"/page-loads?#{[return_to: return_to]}")}
    end
  end

  ## Server

  # running and waiters: monitor ref => tenant; counts: tenant => loads
  # running; lines: tenant => queue of {ref, from}, in the order they came.
  @impl GenServer
  def init(:ok), do: {:ok, %{running: %{}, counts: %{}, waiters: %{}, lines: %{}}}

  @impl GenServer
  def handle_call({:start, tenant_id, mode}, {pid, _tag} = from, state) do
    line = Map.get(state.lines, tenant_id, :queue.new())

    cond do
      Map.get(state.counts, tenant_id, 0) < @max ->
        ref = Process.monitor(pid)
        {:reply, {:ok, ref}, admit(state, ref, tenant_id)}

      mode == :wait and :queue.len(line) < @max_waiting ->
        ref = Process.monitor(pid)

        {:noreply,
         %{
           state
           | waiters: Map.put(state.waiters, ref, tenant_id),
             lines: Map.put(state.lines, tenant_id, :queue.in({ref, from}, line))
         }}

      true ->
        {:reply, {:error, :busy}, state}
    end
  end

  @impl GenServer
  def handle_cast({:done, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref)}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    if Map.has_key?(state.running, ref),
      do: {:noreply, finish(state, ref)},
      else: {:noreply, leave_line(state, ref)}
  end

  defp admit(state, ref, tenant_id) do
    %{
      state
      | running: Map.put(state.running, ref, tenant_id),
        counts: Map.update(state.counts, tenant_id, 1, &(&1 + 1))
    }
  end

  # The load is over: its tenant's next waiter, if any, takes its slot.
  defp finish(state, ref) do
    case Map.pop(state.running, ref) do
      {nil, _running} ->
        state

      {tenant_id, running} ->
        state = %{state | running: running, counts: decrement(state.counts, tenant_id)}

        case :queue.out(Map.get(state.lines, tenant_id, :queue.new())) do
          {{:value, {next, from}}, line} ->
            GenServer.reply(from, {:ok, next})

            %{state | waiters: Map.delete(state.waiters, next)}
            |> put_line(tenant_id, line)
            |> admit(next, tenant_id)

          {:empty, _line} ->
            state
        end
    end
  end

  defp leave_line(state, ref) do
    case Map.pop(state.waiters, ref) do
      {nil, _waiters} ->
        state

      {tenant_id, waiters} ->
        line = :queue.filter(fn {waiter, _from} -> waiter != ref end, state.lines[tenant_id])
        put_line(%{state | waiters: waiters}, tenant_id, line)
    end
  end

  defp put_line(state, tenant_id, line) do
    if :queue.is_empty(line),
      do: %{state | lines: Map.delete(state.lines, tenant_id)},
      else: %{state | lines: Map.put(state.lines, tenant_id, line)}
  end

  defp decrement(counts, tenant_id) do
    case Map.fetch!(counts, tenant_id) do
      1 -> Map.delete(counts, tenant_id)
      n -> Map.put(counts, tenant_id, n - 1)
    end
  end
end
