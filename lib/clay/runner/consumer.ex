defmodule Clay.Runner.Consumer do
  @moduledoc """
  The wakeup-and-sweep loop of a control-plane worker-event consumer. Each
  consumer has a name, which keys its cursors (`Clay.Runner.Cursors`), and a
  consume function `(session_id, opts) -> :ok | {:error, reason}` that reads
  the session's events past its cursor and moves it. It runs a session as
  soon as a `worker_events` wakeup names it, and sessions with unread events
  at start and every 30 seconds, since wakeups can be lost. At start that is
  every session; the sweeps after it only look at sessions whose lease ran in
  the last day.

  Every control node starts one per consumer, and one runs in the cluster:
  the one that holds the `:global` name given as `:id`. The others stand by,
  hearing no wakeups and sweeping nothing, until it stops; then the first to
  see it go takes the name. The one that runs starts the cursors before it
  hears a wakeup (`Clay.Runner.Cursors.start/1`), so turning a consumer on
  replays no history; until that succeeds it tries again every 30 seconds.
  With `on: false` the one that runs only records that the consumer is off
  (`Clay.Runner.Cursors.stop/1`), so turning it on again replays nothing
  written while it was off either.

  Sessions run as tasks under `Clay.TaskSup`, one at a time per session and
  at most four at once, so one session's storage reads don't hold up the
  rest. A session that fails, crashes or runs past its deadline (five
  minutes, `:deadline` to change it) waits for the next sweep, whatever
  wakeups name it before then; every event it acted on stays committed. The
  consume function gets these options:

    * `:stall` - how long one event's reads may run (two minutes); one that
      runs longer should stop the run with `{:error, {:stalled, seq}}`.
    * `:planning` - a function to call with an event's seq before its reads
      start, so the loop knows which event a run that stops was on.
    * `:pass_over` - the seq of an event that stalled, crashed its run or was
      the one being read at the deadline for the third time running: the run
      passes it over as it would a permanent storage error. A database error
      that may pass (`transient?/1`) doesn't count.
  """

  use GenServer
  require Logger

  alias Clay.Runner.Cursors

  @sweep to_timeout(second: 30)
  @recent to_timeout(day: 1)
  @deadline to_timeout(minute: 5)
  @stall to_timeout(minute: 2)
  @max_running 4
  @max_strikes 3

  @doc """
  Options: `:id`, the `:global` name and child id; `:consumer`, the cursor
  name; `:consume`, the consume function; `:on` (default true); `:deadline`
  and `:stall`.
  """
  def child_spec(opts) do
    %{id: Keyword.fetch!(opts, :id), start: {__MODULE__, :start_link, [opts]}}
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Whether a database error may pass: a dropped connection, or SQLSTATE class
  08 (connection), 40 (serialization failure, deadlock), 53 (insufficient
  resources) or 57 (operator intervention). Any other, such as a NUL in text
  or an error Postgrex raises before the server sees the query, fails the
  same way every time. So may a canceled query (57014), which is what a query
  past the client's timeout raises: the same query would be as slow again.
  """
  @spec transient?(Exception.t()) :: boolean()
  def transient?(%DBConnection.ConnectionError{}), do: true
  def transient?(%Postgrex.Error{postgres: %{pg_code: "57014"}}), do: false

  def transient?(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2), _::binary>>}}),
    do: class in ~w(08 40 53 57)

  def transient?(_error), do: false

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       id: Keyword.fetch!(opts, :id),
       consumer: Keyword.fetch!(opts, :consumer),
       consume: Keyword.fetch!(opts, :consume),
       on?: Keyword.get(opts, :on, true),
       queue: [],
       running: %{},
       resting: MapSet.new(),
       strikes: %{},
       deadline: Keyword.get(opts, :deadline, @deadline),
       stall: Keyword.get(opts, :stall, @stall),
       # The running consumer's monitor, while this one stands by.
       standby: nil
     }, {:continue, :lead}}
  end

  @impl GenServer
  def handle_continue(:lead, state) do
    with :no <- :global.register_name(state.id, self()),
         leader when is_pid(leader) <- :global.whereis_name(state.id) do
      {:noreply, %{state | standby: Process.monitor(leader)}}
    else
      :yes -> {:noreply, begin(state)}
      :undefined -> {:noreply, state, {:continue, :lead}}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{standby: ref} = state),
    do: {:noreply, %{state | standby: nil}, {:continue, :lead}}

  def handle_info(_message, %{standby: ref} = state) when is_reference(ref),
    do: {:noreply, state}

  def handle_info(:begin, state), do: {:noreply, begin(state)}

  def handle_info({:runner_wakeup, "worker_events", session_id}, state) do
    if MapSet.member?(state.resting, session_id),
      do: {:noreply, state},
      else: {:noreply, enqueue(state, [session_id])}
  end

  def handle_info({:runner_wakeup, _channel, _session_id}, state), do: {:noreply, state}

  def handle_info(:sweep, state),
    do: {:noreply, sweep(state, DateTime.add(DateTime.utc_now(), -@recent, :millisecond))}

  def handle_info({:planning, pid, seq}, state) do
    case Enum.find(state.running, fn {_ref, run} -> run.task.pid == pid end) do
      {ref, _run} -> {:noreply, put_in(state.running[ref].seq, seq)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({ref, :ok}, %{running: running} = state) when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    strikes = Map.delete(state.strikes, running[ref].session_id)
    {:noreply, finish(%{state | strikes: strikes}, ref)}
  end

  def handle_info({ref, {:error, {:stalled, seq}} = error}, %{running: running} = state)
      when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> count(ref, seq) |> rest(ref, error)}
  end

  def handle_info({ref, {:error, _reason} = error}, %{running: running} = state)
      when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, rest(state, ref, error)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    state = if transient_exit?(reason), do: state, else: count(state, ref, running[ref].seq)
    {:noreply, rest(state, ref, reason)}
  end

  def handle_info({:deadline, ref}, %{running: running} = state) when is_map_key(running, ref) do
    Task.shutdown(running[ref].task, :brutal_kill)
    {:noreply, state |> count(ref, running[ref].seq) |> rest(ref, :deadline)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Wakeups are heard only once the cursors have started, so none reads a
  # session's history.
  defp begin(%{on?: true} = state) do
    {:ok, _moved?} = Cursors.start(state.consumer)
    :ok = Phoenix.PubSub.subscribe(Clay.PubSub, Clay.Runner.Notifications.topic())
    sweep(state, nil)
  rescue
    error -> retry_begin(state, error)
  end

  defp begin(state) do
    :ok = Cursors.stop(state.consumer)
    state
  rescue
    error -> retry_begin(state, error)
  end

  defp retry_begin(state, error) do
    Logger.warning(%{
      event: :worker_event_consumer_start_failed,
      consumer: state.consumer,
      error: Exception.message(error)
    })

    Process.send_after(self(), :begin, @sweep)
    state
  end

  defp sweep(state, since) do
    Process.send_after(self(), :sweep, @sweep)
    enqueue(%{state | resting: MapSet.new()}, pending(state, since))
  end

  # A database that can't answer now is asked again at the next sweep.
  defp pending(state, since) do
    Cursors.pending(state.consumer, since)
  rescue
    error ->
      Logger.warning(%{
        event: :worker_event_sweep_failed,
        consumer: state.consumer,
        error: Exception.message(error)
      })

      []
  end

  defp transient_exit?({exception, _stacktrace}) when is_exception(exception),
    do: transient?(exception)

  defp transient_exit?(_reason), do: false

  defp enqueue(state, session_ids),
    do: start(%{state | queue: Enum.uniq(state.queue ++ session_ids)})

  defp finish(state, ref), do: start(%{state | running: Map.delete(state.running, ref)})

  # The session waits for the next sweep.
  defp rest(state, ref, reason) do
    %{session_id: session_id} = state.running[ref]

    Logger.warning(%{
      event: :worker_event_consumer,
      consumer: state.consumer,
      session_id: session_id,
      reason: inspect(reason)
    })

    finish(
      %{
        state
        | queue: List.delete(state.queue, session_id),
          resting: MapSet.put(state.resting, session_id)
      },
      ref
    )
  end

  # One more strike against event `seq` of the run's session; a run that
  # stopped before reading any event has none to count.
  defp count(state, _ref, nil), do: state

  defp count(state, ref, seq) do
    %{session_id: session_id} = state.running[ref]

    strikes =
      case state.strikes[session_id] do
        {^seq, strikes} -> strikes + 1
        _ -> 1
      end

    %{state | strikes: Map.put(state.strikes, session_id, {seq, strikes})}
  end

  defp start(%{queue: queue, running: running} = state) do
    busy = for %{session_id: session_id} <- Map.values(running), do: session_id

    case Enum.find(queue, &(&1 not in busy)) do
      session_id when is_binary(session_id) and map_size(running) < @max_running ->
        consumer = self()
        # Called in the run's own process, which names it.
        planning = fn seq -> send(consumer, {:planning, self(), seq}) end

        opts =
          [stall: state.stall, planning: planning] ++
            pass_over(state, session_id, state.strikes[session_id])

        consume = state.consume
        task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> consume.(session_id, opts) end)
        Process.send_after(self(), {:deadline, task.ref}, state.deadline)
        run = %{session_id: session_id, task: task, seq: nil}

        start(%{
          state
          | queue: List.delete(queue, session_id),
            running: Map.put(running, task.ref, run)
        })

      _ ->
        state
    end
  end

  defp pass_over(state, session_id, {seq, strikes}) when strikes >= @max_strikes do
    Logger.error(%{
      event: :worker_event_passed_over,
      consumer: state.consumer,
      session_id: session_id,
      seq: seq
    })

    [pass_over: seq]
  end

  defp pass_over(_state, _session_id, _strikes), do: []
end
