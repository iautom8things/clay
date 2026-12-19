defmodule Clay.Studio.Cues do
  @moduledoc """
  Owner-authorized `studio:<project-id>` delivery. Callers never join raw PubSub.

  Publishers receive backpressure before a lossless row is admitted. A publisher
  waits at most five seconds. The server refuses a publish it reaches after its
  deadline, a tenth of that wait before the publisher gives up.
  `publish_async/4` does not wait at all. Reel recording is handed to
  `Clay.Studio.ReelWriter` after admission. The bounded journal retains up to
  twenty turns per project, retiring whole completed turns under byte, turn or
  project pressure. Active turns reserve termination capacity
  inside the 4096-row and global 16 MiB hard caps. The max_rows/max_bytes options
  lower ordinary admission watermarks without consuming that reservation.
  The row_cap/byte_cap options set the hard caps with the same terminal reserve.
  The page_size option can lower the 64-row delivery batch. The max_subscribers
  option can lower the 256-subscriber cap.
  Subscribers receive at most one unacknowledged page, at least 70 ms apart.
  Snapshots are paged from sequence zero; `through_seq` includes stale rows omitted
  from the page. A reconnect can rebuild from zero or continue a known cursor.
  This is a volatile delivery journal, not H1's durable replay archive.
  """
  use GenServer
  alias Clay.{Authz, Projects}
  alias Clay.Studio.{Cue, ReelWriter}
  alias Clay.Workpad.Drafts
  require Logger

  @interval 70
  @phase_interval 500
  @page_size 64
  @max_turns 20
  @max_rows 4096
  @max_bytes 16 * 1024 * 1024
  # A validated payload is at most 8 KiB; escaped identities and envelope fields
  # fit in the remaining 2 KiB. Reserve this inside the hard global byte cap.
  @terminal_bytes 10 * 1024
  @max_subscribers 256
  @max_projects 128
  @publish_timeout 5_000
  @slow_ms 100

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Publishes one cue. A busy or stopped server answers with an error, never an
  exit. The server refuses a publish it reaches after a deadline set a tenth of
  the wait before this call gives up. A publish that answered
  `{:error, :timeout}` is refused unless the server stalls through that tenth.
  """
  def publish(actor, project_id, attrs, server \\ __MODULE__, timeout \\ @publish_timeout) do
    started = System.monotonic_time(:millisecond)

    with {:ok, project, attrs} <- publication(actor, project_id, attrs) do
      # The last tenth of the wait lets the server's answer arrive.
      deadline = System.monotonic_time(:millisecond) + timeout - div(timeout, 10)

      try do
        GenServer.call(server, {:publish, actor, project, attrs, deadline}, timeout)
      catch
        :exit, {:timeout, _} -> {:error, :timeout}
        :exit, _ -> {:error, :unavailable}
      after
        waited = System.monotonic_time(:millisecond) - started

        if waited >= @slow_ms,
          do: Logger.info("studio cue #{attrs.kind} for #{project_id} waited #{waited} ms")
      end
    end
  end

  @doc """
  Queues one cue in order without waiting for admission. The server logs a
  refusal. For producers that must stay responsive, such as the agent process.
  """
  def publish_async(actor, project_id, attrs, server \\ __MODULE__) do
    with {:ok, project, attrs} <- publication(actor, project_id, attrs),
         do: GenServer.cast(server, {:publish, actor, project, attrs, :infinity})
  end

  defp publication(actor, project_id, attrs) do
    with {:ok, attrs} <- Cue.validate(attrs),
         {:ok, project} <- authorized(actor, project_id),
         :ok <- feed(project, attrs.feed_id),
         do: {:ok, project, attrs}
  end

  def subscribe(actor, project_id, opts \\ [], server \\ __MODULE__) do
    with {:ok, project} <-
           authorized_subscription(actor, project_id, Keyword.get(opts, :parent_id)) do
      GenServer.call(server, {:subscribe, self(), actor, project, opts})
    end
  end

  def unsubscribe(ref, server \\ __MODULE__),
    do: GenServer.call(server, {:unsubscribe, self(), ref})

  def ack(ref, turn, seq, server \\ __MODULE__),
    do: GenServer.call(server, {:ack, self(), ref, turn, seq})

  @doc "Queues a browser acknowledgement without waiting for journal disk work."
  def ack_async(ref, turn, seq, server \\ __MODULE__),
    do: GenServer.cast(server, {:ack, self(), ref, turn, seq})

  def resume(ref, cursor, server \\ __MODULE__),
    do: GenServer.call(server, {:resume, self(), ref, cursor})

  @doc "The hard caps and page size this server enforces."
  def limits(server \\ __MODULE__), do: GenServer.call(server, :limits)

  @impl true
  def init(opts) do
    row_cap = min(Keyword.get(opts, :row_cap, @max_rows), @max_rows)
    byte_cap = min(Keyword.get(opts, :byte_cap, @max_bytes), @max_bytes)

    {:ok,
     %{
       projects: %{},
       subscribers: %{},
       bytes: 0,
       pending_bytes: 0,
       reserved_bytes: 0,
       timer: nil,
       reel_opts: Keyword.get(opts, :reel_opts, []),
       page_size: min(Keyword.get(opts, :page_size, @page_size), @page_size),
       row_cap: row_cap,
       byte_cap: byte_cap,
       max_bytes: min(Keyword.get(opts, :max_bytes, byte_cap), byte_cap),
       max_rows: min(Keyword.get(opts, :max_rows, row_cap - 1), row_cap - 1),
       max_projects: min(Keyword.get(opts, :max_projects, @max_projects), @max_projects),
       max_subscribers:
         min(Keyword.get(opts, :max_subscribers, @max_subscribers), @max_subscribers)
     }}
  end

  @impl true
  def handle_call(:limits, _from, state),
    do: {:reply, Map.take(state, [:row_cap, :byte_cap, :page_size, :max_subscribers]), state}

  @impl true
  def handle_call({:publish, actor, project, attrs, deadline}, _from, state) do
    {reply, state} = timed_publish(actor, project, attrs, deadline, state)
    {:reply, reply, state}
  end

  def handle_call({:subscribe, pid, actor, project, opts}, _from, state) do
    if map_size(state.subscribers) >= state.max_subscribers do
      {:reply, {:error, :backpressure}, state}
    else
      ref = Process.monitor(pid)

      sub = %{
        pid: pid,
        actor: actor,
        project: project,
        parent_id: Keyword.get(opts, :parent_id),
        cursor: nil,
        inflight: nil,
        last_sent: nil,
        checked_at: System.monotonic_time(:millisecond),
        snapshot: true
      }

      sub = set_cursor(sub, Keyword.get(opts, :cursor), state)
      state = put_in(state.subscribers[ref], sub)
      {:reply, {:ok, ref}, schedule(state)}
    end
  end

  def handle_call({:unsubscribe, pid, ref}, _from, state) do
    case state.subscribers[ref] do
      %{pid: ^pid} -> {:reply, :ok, remove_sub(state, ref)}
      _ -> {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:ack, pid, ref, turn, seq}, _from, state) do
    {reply, state} = acknowledge(state, pid, ref, turn, seq)
    {:reply, reply, state}
  end

  def handle_call({:resume, pid, ref, cursor}, _from, state) do
    case state.subscribers[ref] do
      %{pid: ^pid} = sub ->
        case authorized_subscription(sub.actor, sub.project.id, sub.parent_id) do
          {:ok, project} ->
            sub = set_cursor(%{sub | project: project, inflight: nil}, cursor, state)
            {:reply, {:ok, sub.cursor}, schedule(put_in(state.subscribers[ref], sub))}

          _ ->
            {:reply, {:error, :forbidden}, remove_sub(state, ref)}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_cast({:publish, actor, project, attrs, deadline}, state) do
    {reply, state} = timed_publish(actor, project, attrs, deadline, state)

    with {:error, reason} <- reply,
         do: Logger.warning("studio cue #{attrs.kind} refused: #{inspect(reason)}")

    {:noreply, state}
  end

  def handle_cast({:ack, pid, ref, turn, seq}, state) do
    {_reply, state} = acknowledge(state, pid, ref, turn, seq)
    {:noreply, state}
  end

  defp timed_publish(actor, project, attrs, deadline, state) do
    {micros, result} = :timer.tc(fn -> admit_publish(actor, project, attrs, deadline, state) end)

    :telemetry.execute([:clay, :studio, :cue], %{duration_us: micros}, %{
      kind: attrs.kind,
      project_id: project.id
    })

    result
  end

  defp admit_publish(actor, project, attrs, deadline, state) do
    original = state

    # The deadline comes after the reads, so a slow read cannot admit a publish
    # whose caller gave up.
    with :ok <- Authz.authorize(actor, :write, project),
         :ok <- feed(project, attrs.feed_id),
         :ok <- in_time(deadline),
         {:ok, state, turn} <- ensure_turn(state, project.id, attrs),
         true <- attrs.generation >= Map.get(turn.generations, attrs.feed_id, -1),
         false <- turn.closed do
      now = System.monotonic_time(:millisecond)
      last = Map.get(turn.phases, attrs.feed_id, now - @phase_interval)

      if attrs.kind == :phase and now - last < @phase_interval do
        # Only the newest phase per feed waits. It receives a sequence on admission.
        pending = Map.put(turn.pending, attrs.feed_id, attrs)
        pending_bytes = state.pending_bytes + pending_size(pending) - pending_size(turn.pending)

        case make_room(state, pending_bytes - state.pending_bytes) do
          {:error, :backpressure} ->
            {{:error, :backpressure}, original}

          {:ok, state} ->
            turn = %{
              turn
              | pending: pending,
                generations: Map.put(turn.generations, attrs.feed_id, attrs.generation)
            }

            state = %{state | pending_bytes: pending_bytes}

            {{:ok, :coalesced}, schedule(put_turn(state, project.id, attrs.turn_id, turn))}
        end
      else
        case admit(state, project, turn, attrs, now) do
          {:ok, state, cue} -> {{:ok, cue}, schedule(state)}
          error -> {error, original}
        end
      end
    else
      false -> {{:error, :stale_generation}, state}
      true -> {{:error, :turn_closed}, state}
      error -> {error, state}
    end
  end

  defp in_time(:infinity), do: :ok

  defp in_time(deadline) do
    if System.monotonic_time(:millisecond) < deadline, do: :ok, else: {:error, :timeout}
  end

  defp acknowledge(state, pid, ref, turn, seq) do
    case state.subscribers[ref] do
      %{pid: ^pid, inflight: {^turn, ^seq}} = sub ->
        sub = %{sub | inflight: nil, cursor: {turn, seq}, snapshot: false}
        {:ok, schedule(put_in(state.subscribers[ref], sub))}

      _ ->
        {{:error, :invalid_ack}, state}
    end
  end

  @impl true
  def handle_info(:flush, state) do
    now = System.monotonic_time(:millisecond)
    state = %{state | timer: nil} |> flush_phases(now)
    state = Enum.reduce(Map.keys(state.subscribers), state, &deliver(&2, &1, now))
    {:noreply, schedule(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, remove_sub(state, ref)}

  defp authorized(actor, id) do
    case Projects.get(actor, id) do
      {:ok, %{parent_id: nil} = project} ->
        {:ok, project}

      {:ok, project} ->
        with {:ok, parent} <- Projects.get(project.parent_id),
             true <- parent.tenant_id == project.tenant_id and is_nil(parent.parent_id) do
          {:ok, project}
        else
          _ -> {:error, :forbidden}
        end

      _ ->
        {:error, :forbidden}
    end
  end

  defp authorized_subscription(actor, id, parent_id) do
    with {:ok, project} <- authorized(actor, id) do
      if is_nil(parent_id) or
           (project.parent_id == parent_id and Clay.Proposals.feed_open?(project)),
         do: {:ok, project},
         else: {:error, :forbidden}
    end
  end

  defp feed(_project, "main"), do: :ok

  defp feed(project, "draft:" <> id) do
    case Drafts.get(project, id) do
      {:ok, _} -> :ok
      _ -> {:error, :forbidden_feed}
    end
  end

  defp feed(_project, _id), do: {:error, :forbidden_feed}

  defp ensure_turn(state, id, attrs) do
    case get_in(state.projects, [id, :turns, attrs.turn_id]) do
      nil -> new_turn(state, id, attrs)
      turn -> {:ok, state, turn}
    end
  end

  defp new_turn(state, id, attrs) do
    with {:ok, state} <-
           reclaim_until(state, fn state ->
             Map.has_key?(state.projects, id) or map_size(state.projects) < state.max_projects
           end),
         {:ok, state} <-
           reclaim_until(
             state,
             fn state ->
               project = state.projects[id]
               project == nil or length(project.order) < @max_turns
             end,
             id
           ) do
      project = Map.get(state.projects, id, %{turns: %{}, order: [], current: nil})
      reserve = if Cue.terminal?(attrs.kind), do: 0, else: @terminal_bytes

      turn = %{
        rows: :queue.new(),
        seq: 0,
        bytes: 0,
        reserve: reserve,
        started: System.monotonic_time(:millisecond),
        at_ms: 0,
        generations: %{},
        phases: %{},
        pending: %{},
        closed: false
      }

      project = %{
        project
        | turns: Map.put(project.turns, attrs.turn_id, turn),
          order: project.order ++ [attrs.turn_id],
          current: attrs.turn_id
      }

      state = %{state | reserved_bytes: state.reserved_bytes + reserve}
      {:ok, put_in(state.projects[id], project), turn}
    end
  end

  # Whole completed turns are the eviction unit. Retained snapshots stay complete,
  # and a subscriber whose turn retires receives an explicit snapshot reset.
  defp reclaim_until(state, fits?, project_id \\ nil) do
    if fits?.(state) do
      {:ok, state}
    else
      candidate =
        for {id, project} <- state.projects,
            project_id == nil or id == project_id,
            turn_id <- project.order,
            turn = project.turns[turn_id],
            turn.closed,
            do: {turn.started, id, turn_id}

      case Enum.min_by(candidate, &elem(&1, 0), fn -> nil end) do
        nil -> {:error, :backpressure}
        {_, id, turn_id} -> reclaim_until(retire_turn(state, id, turn_id), fits?, project_id)
      end
    end
  end

  defp retire_turn(state, id, turn_id) do
    project = state.projects[id]
    turn = project.turns[turn_id]
    order = List.delete(project.order, turn_id)

    projects =
      if order == [] do
        Map.delete(state.projects, id)
      else
        Map.put(state.projects, id, %{
          project
          | turns: Map.delete(project.turns, turn_id),
            order: order,
            current: List.last(order)
        })
      end

    %{state | projects: projects, bytes: state.bytes - turn.bytes}
  end

  defp make_room(state, extra, released_reserve \\ 0, terminating? \\ false) do
    fits? = fn state ->
      used = state.bytes + state.pending_bytes + extra
      used + state.reserved_bytes - released_reserve <= state.byte_cap
    end

    case reclaim_until(state, fn state ->
           fits?.(state) and state.bytes + state.pending_bytes + extra <= state.max_bytes
         end) do
      {:error, :backpressure} when terminating? -> reclaim_until(state, fits?)
      result -> result
    end
  end

  defp admit(state, project, turn, attrs, now) do
    id = project.id

    cue =
      struct!(
        Cue,
        Map.merge(attrs, %{
          project_id: id,
          seq: turn.seq + 1,
          at_ms: max(turn.at_ms, now - turn.started)
        })
      )

    bytes = byte_size(Jason.encode!(cue))

    pending = if Cue.terminal?(cue.kind), do: %{}, else: Map.delete(turn.pending, cue.feed_id)
    pending_bytes = state.pending_bytes + pending_size(pending) - pending_size(turn.pending)

    terminal? = Cue.terminal?(cue.kind)
    released_reserve = if terminal?, do: turn.reserve, else: 0
    extra = bytes + pending_bytes - state.pending_bytes

    with true <- terminal? or turn.seq < state.max_rows,
         {:ok, state} <- make_room(state, extra, released_reserve, terminal? and turn.seq > 0) do
      turn = %{
        turn
        | seq: cue.seq,
          at_ms: cue.at_ms,
          bytes: turn.bytes + bytes,
          reserve: turn.reserve - released_reserve,
          rows: :queue.in(cue, turn.rows),
          generations: Map.put(turn.generations, cue.feed_id, cue.generation),
          closed: terminal?
      }

      turn =
        if cue.kind == :phase,
          do: %{turn | phases: Map.put(turn.phases, cue.feed_id, now)},
          else: turn

      turn = %{turn | pending: pending}

      state = %{
        state
        | bytes: state.bytes + bytes,
          pending_bytes: pending_bytes,
          reserved_bytes: state.reserved_bytes - released_reserve
      }

      writer = Keyword.get(state.reel_opts, :writer, ReelWriter)
      ReelWriter.record(project, cue, state.reel_opts, writer)
      # Start a new turn's delivery window after admission, so an already
      # queued timer cannot split its first burst immediately.
      turn =
        if cue.seq == 1,
          do: Map.put(turn, :ready_at, System.monotonic_time(:millisecond) + @interval),
          else: turn

      {:ok, put_turn(state, id, attrs.turn_id, turn), cue}
    else
      _ -> {:error, :backpressure}
    end
  end

  defp pending_size(pending),
    do: Enum.reduce(pending, 0, fn {_, attrs}, size -> size + byte_size(Jason.encode!(attrs)) end)

  defp put_turn(state, id, turn_id, turn), do: put_in(state.projects[id].turns[turn_id], turn)

  defp flush_phases(state, now) do
    pending =
      for {id, project} <- state.projects,
          {turn_id, turn} <- project.turns,
          {feed, attrs} <- turn.pending,
          do: {id, turn_id, feed, attrs}

    Enum.reduce(pending, state, fn {id, turn_id, feed, attrs}, state ->
      turn = state.projects[id].turns[turn_id]

      if now - Map.fetch!(turn.phases, feed) >= @phase_interval and
           attrs.generation >= Map.get(turn.generations, feed, -1) do
        with {:ok, project} <- Projects.get(id),
             {:ok, state, _} <- admit(state, project, turn, attrs, now) do
          state
        else
          _ -> state
        end
      else
        state
      end
    end)
  end

  defp deliver(state, ref, now) do
    sub = state.subscribers[ref]
    project = state.projects[sub.project.id]

    ready? =
      sub.inflight == nil and project != nil and
        (sub.last_sent == nil or now - sub.last_sent >= @interval)

    if ready? or now - sub.checked_at >= 1_000 do
      case authorized_subscription(sub.actor, sub.project.id, sub.parent_id) do
        {:ok, current_project} ->
          sub = %{sub | project: current_project, checked_at: now}
          state = put_in(state.subscribers[ref], sub)
          if ready?, do: deliver_page(state, ref, sub, project, now), else: state

        _ ->
          send(sub.pid, {:studio_cues_closed, ref})
          remove_sub(state, ref)
      end
    else
      state
    end
  end

  defp deliver_page(state, ref, sub, project, now) do
    {turn_id, seq, reset?} =
      case sub.cursor do
        {id, seq} when is_map_key(project.turns, id) -> {id, seq, false}
        _ -> {project.current, 0, true}
      end

    turn = project.turns[turn_id]

    cond do
      now < turn.ready_at ->
        state

      seq < turn.seq ->
        through = min(seq + state.page_size, turn.seq)
        rows = turn.rows |> :queue.to_list() |> Enum.slice(seq, state.page_size)

        rows = Enum.filter(rows, &(feed(sub.project, &1.feed_id) == :ok))

        {rows, chapters} =
          Enum.split_with(rows, &(&1.generation == turn.generations[&1.feed_id]))

        # Historical facts reconstruct Talk, but must never reach geometry or
        # director consumers. Both lists together stay within one bounded page.
        chapters = Enum.reject(chapters, &(&1.kind == :phase))

        envelope = %{
          topic: "studio:#{sub.project.id}",
          project_id: sub.project.id,
          turn_id: turn_id,
          from_seq: seq + 1,
          through_seq: through,
          snapshot: sub.snapshot or reset?,
          cues: rows,
          chapter_cues: chapters,
          generations: turn.generations
        }

        send(sub.pid, {:studio_cues, ref, envelope})
        sub = %{sub | inflight: {turn_id, through}, last_sent: now}
        put_in(state.subscribers[ref], sub)

      next_id = next_turn(project, turn_id) ->
        deliver_page(state, ref, %{sub | cursor: {next_id, 0}, snapshot: false}, project, now)

      true ->
        state
    end
  end

  defp next_turn(project, id) do
    case Enum.drop_while(project.order, &(&1 != id)) do
      [^id, next | _] -> next
      _ -> nil
    end
  end

  defp set_cursor(sub, {id, seq}, state) when is_binary(id) and is_integer(seq) and seq >= 0 do
    turn = get_in(state.projects, [sub.project.id, :turns, id])

    if turn && seq <= turn.seq,
      do: %{sub | cursor: {id, seq}, snapshot: false},
      else: %{sub | cursor: nil, snapshot: true}
  end

  defp set_cursor(sub, _, _state), do: %{sub | cursor: nil, snapshot: true}

  defp remove_sub(state, ref) do
    Process.demonitor(ref, [:flush])
    %{state | subscribers: Map.delete(state.subscribers, ref)}
  end

  defp schedule(%{timer: nil} = state) do
    if map_size(state.subscribers) > 0 or
         Enum.any?(state.projects, fn {_, project} ->
           Enum.any?(project.turns, fn {_, turn} -> map_size(turn.pending) > 0 end)
         end),
       do: %{state | timer: Process.send_after(self(), :flush, @interval)},
       else: state
  end

  defp schedule(state), do: state
end
