defmodule Clay.Agent do
  @moduledoc """
  One conversation per project, driven through a headless agent CLI
  (`Clay.Agent.Claude` or `Clay.Agent.Codex`).

  Each turn spawns the CLI in the project directory with Clay's MCP server
  attached, resuming the backend's session, and streams its output into
  `Clay.Chat`. A message sent while a turn runs joins it at the agent's next
  step when the runtime takes input mid-turn (`steers?/1`): Claude's SDK
  sidecar and Codex app-server. Otherwise, or when the runtime refuses it,
  messages are queued and go out together when the turn finishes. A comment
  on a picture or note reaches the running CLI in its next Clay tool result
  (`Clay.Workpad.Comments`).

  When a turn ends on an assembly, Clay checks Main in a visible advisory
  task. Findings never start another CLI turn or withhold an export, and a
  check that runs past a few seconds no longer holds the turn open. The
  revision saves once with the person's requested turn and settles an open
  fit claim on the changed part (`Clay.FitClaims.settle_turn/4`).

  A turn ends when its CLI exits. After the model's reply (Claude's
  `end_turn`), a CLI that prints nothing more for a few seconds ends the turn
  as done: Claude Code can hang there after a subagent ran.

  A local turn that resumes a conversation opens with what the user changed
  in the app since the agent last looked (`Clay.Agent.Seen`, docs/AGENT.md).

  Before a project's first turn, `Clay.TemplateRouter` may answer a message
  with a template offer instead of starting the CLI;
  `decline_template/2` sends that message to the agent after all.

  On hosted control a turn always runs Codex on the project's worker,
  whatever `agent_backend` says: a `Clay.Runner.Turn` takes the port's place.
  The chat consumer posts its replies, and the agent goes idle when the Turn ends. `stop_turn/1` writes
  `stop` and the agent keeps running until then, and then says "Stopped.";
  the deadline writes `stop` too, then pauses the allowance, as
  `"session_lease"` when the session's lease set it. `reset/1`
  writes `stop`, drops the Turn and clears the `"codex"` session marker, so
  the next turn starts a fresh thread. Hosted turns skip the guard, History
  revisions, `Usage.record`, the cost ceiling and `Chat.export`: the gateway
  meters their spend.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Clay.{Chat, FitClaims, History, Jobs, Projects, TemplateRouter}

  alias Clay.Agent.{
    Activity,
    Backend,
    Catalog,
    Claude,
    Guard,
    Handoff,
    Launch,
    Namer,
    Narrator,
    Seen,
    TurnClock,
    Usage
  }

  alias Clay.Proposals.Briefing
  alias Clay.Runner.Turn
  alias Clay.Workpad.{Comments, Drafts}

  @idle_shutdown to_timeout(minute: 30)
  # What a reader sees of an agent that has published nothing (`last_status/1`).
  @at_rest %{status: :idle, activity: nil, running_choice: nil, queue: []}

  @doc "Sends the person's words, with optional context for the agent that stays out of the chat row."
  def send_message(slug, text, images \\ [], context \\ nil) do
    message = if context, do: {:message, text, images, context}, else: {:message, text, images}
    submit(slug, message)
  end

  @doc "Queues a follow-up message for the next turn without steering the running turn."
  def enqueue_message(slug, text, images \\ [], context \\ nil) do
    submit(slug, {:message, text, images, context, [mode: :queue]})
  end

  @doc "Atomically interrupts any running turn and sends this message as the next turn."
  def interrupt_and_send(slug, text, images \\ [], context \\ nil) do
    submit(slug, {:interrupt_and_send, text, images, context})
  end

  @doc "Edits the text of a queued or declined message before it runs."
  def edit_queued(slug, message_id, text) when is_binary(message_id) and is_binary(text) do
    if pid = whereis(slug),
      do: GenServer.call(pid, {:edit_queued, message_id, text}, to_timeout(minute: 1)),
      else: {:error, :not_queued}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Withdraws and cancels a queued or declined message before it runs."
  def cancel_queued(slug, message_id) when is_binary(message_id) do
    if pid = whereis(slug),
      do: GenServer.call(pid, {:cancel_queued, message_id}, to_timeout(minute: 1)),
      else: {:error, :not_queued}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Sends a queued or declined message into the currently running steerable turn."
  def steer_queued(slug, message_id) when is_binary(message_id) do
    if pid = whereis(slug),
      do: GenServer.call(pid, {:steer_queued, message_id}, to_timeout(minute: 1)),
      else: {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Atomically interrupts any running turn (if busy) and starts this queued message as the next turn."
  def send_queued_now(slug, message_id) when is_binary(message_id) do
    if pid = whereis(slug),
      do: GenServer.call(pid, {:send_queued_now, message_id}, to_timeout(minute: 1)),
      else: {:error, :not_queued}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Sends a contender's answer from its Compare card. Its agent takes the answer
  only while the round leaves Take open (`Clay.Proposals.answer_closed/2`,
  `repick` while the person picks a different one) and otherwise replies
  `{:error, {:closed, reason}}`, so a pick claimed after the card was read
  starts no turn.
  """
  def answer(slug, text, repick), do: submit(slug, {:answer, text, repick})

  # Hands a recovered never-started proposal's initial request to its agent.
  # Unlike send_message/4, database failures before the agent accepts or starts
  # the turn propagate as DBConnection.ConnectionError / Postgrex.Error so
  # startup recovery can retry without losing the request, while retries never
  # replay a request this agent already accepted or recorded.
  @doc false
  def deliver_proposal(slug, text, images \\ []) do
    project_id = Projects.get!(slug).id

    try do
      case GenServer.call(
             ensure_started(project_id),
             {:deliver_proposal, text, images},
             to_timeout(minute: 1)
           ) do
        {:error, {:database, error, stacktrace}} -> reraise error, stacktrace
        result -> result
      end
    catch
      :exit, _ ->
        Chat.notify_transient(project_id,
          text:
            "Could not confirm your request. Check your conversation before sending it again.",
          level: "error"
        )

        {:error, :submission_interrupted}
    end
  end

  defp submit(slug, message) do
    project_id = Projects.get!(slug).id

    try do
      GenServer.call(
        ensure_started(project_id),
        message,
        to_timeout(minute: 1)
      )
    catch
      :exit, _ ->
        Chat.notify_transient(project_id,
          text:
            "Could not confirm your request. Check your conversation before sending it again.",
          level: "error"
        )

        {:error, :submission_interrupted}
    end
  end

  @doc "Comments on a recorded picture, note or owned mesh pin. Hosted turns do not accept comments."
  def comment(slug, item, text) do
    if Clay.Hosted.enabled?() do
      {:error, :unavailable}
    else
      with {:ok, project} <- Projects.get(slug) do
        comment_call(project.id, item, text)
      end
    end
  rescue
    error ->
      Logger.warning("Comment submission failed: #{Exception.message(error)}")
      {:error, :submission_interrupted}
  catch
    :exit, reason ->
      Logger.warning("Comment submission interrupted: #{inspect(reason)}")
      {:error, :submission_interrupted}
  end

  defp comment_call(project_id, item, text) do
    GenServer.call(
      ensure_started(project_id),
      {:comment, item, text},
      to_timeout(minute: 1)
    )
  end

  @doc "Takes pending comments once, only from an already running local CLI."
  def take_comments(project_id) do
    unless Clay.Hosted.enabled?() do
      case Registry.lookup(Clay.AgentRegistry, project_id) do
        [{pid, _}] when pid != self() ->
          GenServer.call(
            pid,
            :take_comments,
            Application.get_env(:clay, :agent_comment_take_timeout, to_timeout(second: 2))
          )

        _ ->
          nil
      end
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  Sends the request a template was offered for (`offer_id`, a chat entry of
  kind `template`) to the agent after all. Only while nothing was said after
  the offer (otherwise `{:error, :settled}`) and the agent is idle (otherwise
  `{:error, :busy}`).
  """
  def decline_template(slug, offer_id) do
    GenServer.call(
      ensure_started(Projects.get!(slug).id),
      {:decline_template, offer_id},
      to_timeout(minute: 1)
    )
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Sends on a chat request screening stopped, after the operator released it
  (`Clay.Screening.release/1`): the private message joins the history and
  goes to the agent like a new one, and the chat says it was cleared. Refuses
  with `{:error, :sent_again}` when the request already reached Clay another
  way, and `{:error, :published}` when this one did.
  """
  def release(slug, decision) do
    GenServer.call(
      ensure_started(Projects.get!(slug).id),
      {:release, decision.id, decision.message_id},
      to_timeout(minute: 1)
    )
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def stop_turn(slug), do: if(pid = whereis(slug), do: GenServer.cast(pid, :stop_turn))

  @doc """
  Whether a running turn of the project's agent takes a message at its next
  step. Claude takes one on the SDK transport and Codex on app-server; other
  runtimes queue it for the next turn, and the composer offers Stop and send.
  """
  def steers?(project) do
    not hosted?() and
      case Backend.for(Map.get(project, :agent_backend)) do
        Claude -> Claude.transport() == :sdk
        Clay.Agent.Codex -> Clay.Agent.Codex.transport() == :app_server
        _ -> false
      end
  end

  def continue(slug),
    do: GenServer.call(ensure_started(Projects.get!(slug).id), :continue, to_timeout(minute: 1))

  def reset(slug) do
    if pid = whereis(slug) do
      GenServer.call(pid, :reset)
    else
      unless hosted?() do
        project = Projects.get!(slug)

        for comment <- recover_comments(project),
            do: Chat.append(project, :pad_comment_state, comment: comment.id, state: "dropped")
      end

      forget_session(slug)
    end
  end

  @doc """
  What the project's agent is doing: `:running`, `:stopping`, `:idle`, or
  `:queued` when no turn runs but a message waits for one. A proposal's
  message waits while its round is being picked or all proposal turn slots
  are taken (`Clay.Proposals.Queue.admit/1`), and runs once admitted. Callers
  that only ask whether a turn runs read `:queued` as not running.

  It asks the agent, so the answer comes after every message already sent to
  it, and waits up to `timeout` for a busy one. A page reads `last_status/1`.
  """
  def status(slug, timeout \\ 5000),
    do: if(pid = whereis(slug), do: GenServer.call(pid, :status, timeout), else: :idle)

  @doc """
  The status `status/2` answers, as the agent last published it in its
  registry entry. It never waits on the agent, whose callbacks can run long
  on a loaded machine. The agent publishes at the end of every message it
  handles and before each `{:agent, status}` broadcast, so a reader that
  subscribes to the project's chat first and reads second misses no change.
  """
  def last_status(slug), do: published(slug).status

  @doc """
  The id of the local turn whose agent is still running in this project, or nil. It is
  nil from the moment the agent's process ends, while the turn's closing checks still
  run: a tool call that outlives its agent has nobody to answer. Reads the registry,
  never the agent.
  """
  def turn(project_id) do
    case Registry.lookup(Clay.AgentRegistry, {:agent_calls, project_id}) do
      [{_pid, turn}] -> turn
      [] -> nil
    end
  end

  @doc "Whether `turn`, read earlier with `turn/1`, is still running. No turn to check is live."
  def turn_live?(_project_id, nil), do: true
  def turn_live?(project_id, turn), do: turn(project_id) == turn

  @doc """
  Runs one of Clay's own tools for the turn that called it. The time it takes is
  left out of that turn's limit (`Clay.Agent.TurnClock`).
  """
  def waiting(_project_id, nil, fun), do: fun.()

  def waiting(project_id, turn, fun) do
    tool_wait(project_id, :enter, turn)

    try do
      fun.()
    after
      tool_wait(project_id, :leave, turn)
    end
  end

  defp tool_wait(project_id, edge, turn) do
    case Registry.lookup(Clay.AgentRegistry, {:studio_turn, project_id}) do
      [{pid, ^turn}] -> send(pid, {:tool_wait, edge, turn, System.monotonic_time(:millisecond)})
      _ -> :ok
    end
  end

  @doc """
  Moves the project's folder to its name (`Clay.Agent.Namer.move_folder/1`)
  once it is quiet: `Namer.folder_delay/0` from now, with no turn or job
  running then. A turn running then moves it when it ends.
  """
  def follow_title(slug),
    do: GenServer.cast(ensure_started(Projects.get!(slug).id), :follow_title)

  @doc """
  What the running turn is doing (`Clay.Agent.Activity.view/1`), or nil.
  Published and read like `last_status/1`.
  """
  def activity(slug), do: published(slug).activity

  @doc """
  The immutable harness/model/effort snapshot of the currently running turn,
  or nil when idle. Published and read like `last_status/1`.
  """
  def running_choice(slug), do: Map.get(published(slug), :running_choice)

  @doc "The pending/steering queue for the project, read without blocking the agent."
  def pending_queue(slug), do: Map.get(published(slug), :queue, [])

  defp published(identifier) do
    with {:ok, id} <- lookup_agent_id(identifier),
         [{_pid, %{status: _, activity: _} = published}] <-
           Registry.lookup(Clay.AgentRegistry, id) do
      published
    else
      _ -> @at_rest
    end
  end

  defp whereis(identifier) do
    with {:ok, id} <- lookup_agent_id(identifier),
         [{pid, _}] <- Registry.lookup(Clay.AgentRegistry, id) do
      pid
    else
      _ -> nil
    end
  end

  defp lookup_agent_id(%Clay.Project{id: id}) when is_binary(id), do: {:ok, id}

  defp lookup_agent_id(identifier) when is_binary(identifier) do
    case Registry.lookup(Clay.AgentRegistry, identifier) do
      [_ | _] ->
        {:ok, identifier}

      [] ->
        case Ecto.UUID.cast(identifier) do
          {:ok, id} ->
            {:ok, id}

          :error ->
            case Projects.get(identifier) do
              {:ok, project} -> {:ok, project.id}
              _ -> :error
            end
        end
    end
  end

  defp lookup_agent_id(_), do: :error

  defp ensure_started(project_id) do
    case DynamicSupervisor.start_child(Clay.AgentSup, {__MODULE__, project_id}) do
      {:ok, pid} ->
        pid

      {:error, {:already_started, pid}} ->
        pid

      {:error, {error, stacktrace}}
      when is_struct(error, DBConnection.ConnectionError) or is_struct(error, Postgrex.Error) ->
        reraise error, stacktrace

      {:error, {:EXIT, {error, stacktrace}}}
      when is_struct(error, DBConnection.ConnectionError) or is_struct(error, Postgrex.Error) ->
        reraise error, stacktrace
    end
  end

  def start_link({identifier, opts}), do: start_link(identifier, opts)
  def start_link(identifier), do: start_link(identifier, [])

  def start_link(identifier, opts) do
    id = Projects.get!(identifier).id

    GenServer.start_link(__MODULE__, {id, opts},
      name: {:via, Registry, {Clay.AgentRegistry, id, @at_rest}}
    )
  end

  @impl GenServer
  def init({slug, opts}) do
    Process.flag(:trap_exit, true)
    project = Projects.get!(slug)
    Chat.recover_turn(project)
    Phoenix.PubSub.subscribe(Clay.PubSub, "project_metadata:#{project.id}")
    Chat.subscribe(project.id)
    comments = if hosted?(), do: [], else: recover_comments(project)

    {:ok,
     %{
       slug: slug,
       project: project,
       draft_text: "",
       draft_timer: nil,
       draft_delay: Keyword.get(opts, :draft_delay, 500),
       port: nil,
       deadline: nil,
       timer: nil,
       clock: TurnClock.new(),
       # When the CLI last printed anything, and the tool calls still running.
       active_at: nil,
       open_tools: MapSet.new(),
       note_tools: MapSet.new(),
       note_call: false,
       note_result: false,
       note_input: false,
       # What the turn is doing now, the view last broadcast and when, and
       # the request and narrator of a local turn.
       activity: nil,
       activity_sent: {nil, 0},
       request: nil,
       narrator: nil,
       backend: nil,
       usage: Usage.new(),
       usage_sent: nil,
       usage_backend: nil,
       queue: [],
       queue_seq: 0,
       queue_sent: [],
       # Messages sent into the running turn that its runtime hasn't confirmed taking yet.
       steers: [],
       # Cancelled local ports finishing teardown asynchronously so Stop never blocks the UI.
       draining: %{},
       # Hosted atomic interrupt-and-send message waiting for the stopped worker turn to end.
       pending_interrupt_send: nil,
       comments: comments,
       carrying: [],
       comment_key: nil,
       partial: "",
       done: false,
       retried: false,
       turn: nil,
       reply: nil,
       first_reply: nil,
       asked: false,
       before: nil,
       baseline: nil,
       fit: nil,
       fit_carry: nil,
       started: nil,
       screening: nil,
       screen_queue: [],
       routing: nil,
       guard: nil,
       guard_job: nil,
       # What the user changed in the app (Clay.Agent.Seen), until a turn opens with it.
       seen_note: nil,
       run_cost: Decimal.new(0),
       plan_token: nil,
       # A Claude SDK turn's settings to check and its write guard, or nil.
       sdk: nil,
       codex: nil,
       # Background tasks the CLI waits on after its reply.
       background: 0,
       # Whether the model ended its reply (`:replied`): a quiet CLI is then done, not stuck.
       replied: false,
       # A hosted turn's monitor, and whether the user stopped it.
       turn_ref: nil,
       turn_id: nil,
       turn_choice: nil,
       stopping: false
     }, @idle_shutdown}
  end

  @impl GenServer
  def handle_cast(message, state) do
    message |> dispatch_cast(state) |> publish()
  rescue
    _ -> {:stop, :agent_failure, state}
  catch
    _, _ -> {:stop, :agent_failure, state}
  end

  defp dispatch_cast(:proposal_ready, state) do
    state = maybe_start(state)
    {:noreply, state, timeout(state)}
  end

  defp dispatch_cast(:follow_title, state) do
    Process.send_after(self(), :follow_title, Namer.folder_delay())
    {:noreply, state, timeout(state)}
  end

  defp dispatch_cast(:stop_turn, %{stopping: true} = state), do: {:noreply, state}

  defp dispatch_cast(:stop_turn, state) do
    cond do
      # Hosted worker: Stop marks stopping and waits for the remote worker's turn to end.
      is_pid(state.port) ->
        state = flush_draft(state)
        state = state |> cancel_screening() |> cancel_routing() |> pause_queue()
        state = %{state | stopping: true, pending_interrupt_send: nil}
        announce(state, :stopping)
        Turn.stop(state.port)
        {:noreply, sync_queue(state)}

      is_port(state.port) or not is_nil(state.guard) or not is_nil(state.screening) or
          not is_nil(state.routing) ->
        state = cancel_local_turn(state, announce_idle?: true)
        {:noreply, state, timeout(state)}

      true ->
        state = state |> pause_queue() |> sync_queue()
        announce(state, :idle)
        {:noreply, state, timeout(state)}
    end
  end

  defp queue_message(state, text, images, message_id \\ nil, opts \\ []) do
    prompt = Keyword.get(opts, :prompt, text)
    context = Keyword.get(opts, :context)
    {item, state} = next_queue_item(state, message_id, text, prompt, images, context, opts)

    state =
      if Keyword.get(opts, :front, false),
        do: %{state | queue: [item | state.queue]},
        else: %{state | queue: state.queue ++ [item]}

    state |> maybe_start() |> sync_queue()
  end

  defp next_queue_item(state, message_id, text, prompt, images, context, opts) do
    seq = Keyword.get(opts, :seq) || state.queue_seq + 1
    queue_seq = max(state.queue_seq, seq)

    item = %{
      id: message_id,
      text: text,
      prompt: prompt,
      images: images,
      context: context,
      seq: seq,
      state: Keyword.get(opts, :state, :queued),
      auto_start: Keyword.get(opts, :auto_start, true),
      carried_comment: Keyword.get(opts, :carried_comment, false)
    }

    {item, %{state | queue_seq: queue_seq}}
  end

  defp auto_start_item?(%{} = item), do: Map.get(item, :auto_start, true)
  defp auto_start_item?(_), do: true

  defp pause_queue(state) do
    %{
      state
      | queue:
          Enum.map(state.queue, fn
            %{} = item -> %{item | auto_start: false}
            item -> item
          end)
    }
  end

  defp queue_view(state) do
    steers =
      for s <- Map.get(state, :steers, []), is_binary(s.id) do
        %{id: s.id, text: s.text, images: s.images, state: :sending, paused: false, seq: s.seq}
      end

    queued =
      for item <- Map.get(state, :queue, []),
          is_map(item) and is_binary(item.id) and not Map.get(item, :carried_comment, false) do
        %{
          id: item.id,
          text: item.text,
          images: item.images,
          state: item.state,
          paused: not item.auto_start,
          seq: item.seq
        }
      end

    (steers ++ queued)
    |> Enum.sort_by(& &1.seq)
    |> Enum.map(&Map.delete(&1, :seq))
  end

  defp sync_queue(state) do
    view = queue_view(state)

    if view != state.queue_sent do
      Registry.update_value(Clay.AgentRegistry, state.slug, &Map.put(&1, :queue, view))
      Chat.broadcast(state.slug, {:agent_queue, view})
      %{state | queue_sent: view}
    else
      state
    end
  end

  defp start_screening(
         %{screening: nil, screen_queue: [{text, images, message_id} | rest]} = state
       ) do
    slug = state.slug

    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        Clay.Screening.screen(slug, text, message_id: message_id)
      end)

    announce(state, :running)
    %{state | screening: {task, text, images}, screen_queue: rest}
  end

  defp start_screening(state), do: state

  defp cancel_screening(state) do
    if state.screening do
      {task, _, _} = state.screening
      Task.shutdown(task, :brutal_kill)
    end

    %{state | screening: nil, screen_queue: []}
  end

  # A template the router finds is offered instead of starting the agent
  # (Clay.TemplateRouter); messages sent meanwhile wait in the queue.
  defp route_or_queue(
         %{port: nil, guard: nil, routing: nil, draining: draining} = state,
         text,
         images,
         message_id,
         opts
       )
       when map_size(draining) == 0 do
    if not Enum.any?(state.queue, &auto_start_item?/1) and
         TemplateRouter.route?(Projects.get!(state.slug), images) do
      prompt = Keyword.get(opts, :prompt, text)
      task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> TemplateRouter.route(prompt) end)
      announce(state, :running)
      %{state | routing: {task, prompt}}
    else
      queue_message(state, text, images, message_id, opts)
    end
  end

  defp route_or_queue(state, text, images, message_id, opts),
    do: queue_message(state, text, images, message_id, opts)

  defp route_or_queue(state, text, images, message_id),
    do: route_or_queue(state, text, images, message_id, [])

  defp cancel_routing(%{routing: {task, _text}} = state) do
    Task.shutdown(task, :brutal_kill)
    %{state | routing: nil}
  end

  defp cancel_routing(state), do: state

  defp offer_template(state, text, entry, score) do
    Chat.append(Projects.get!(state.slug), :template,
      template: entry["name"],
      title: entry["title"],
      description: entry["description"],
      image: entry["image"],
      prompt: text,
      score: score
    )

    idle(state)
  end

  # Every message the agent handles ends here, so `last_status/1`,
  # `activity/1` and `pending_queue/1` read what the agent would answer, without asking it.
  defp publish(result) do
    case result do
      {:reply, _reply, state} -> publish_state(state)
      {:reply, _reply, state, _timeout} -> publish_state(state)
      {:noreply, state} -> publish_state(state)
      {:noreply, state, _timeout} -> publish_state(state)
      _stop -> :ok
    end

    result
  end

  defp publish_state(state) do
    published = %{
      status: status_of(state),
      activity: activity_of(state),
      running_choice: state[:turn_choice],
      queue: queue_view(state)
    }

    Registry.update_value(Clay.AgentRegistry, state.slug, fn _ -> published end)
  end

  # Publishes before the broadcast: a page that subscribed too late for the
  # message reads the new status instead.
  defp announce(state, status) do
    published = %{
      status: status,
      activity: activity_of(state, status),
      running_choice: if(status in [:running, :stopping], do: state[:turn_choice], else: nil),
      queue: queue_view(state)
    }

    Registry.update_value(Clay.AgentRegistry, state.slug, fn _ -> published end)
    Chat.broadcast(state.slug, {:agent, status})
  end

  defp announce_activity(state, view) do
    Registry.update_value(Clay.AgentRegistry, state.slug, &%{&1 | activity: view})
    Chat.broadcast(state.slug, {:agent_activity, view})
  end

  defp status_of(state) do
    case agent_status(state) do
      :idle ->
        if Enum.any?(state.queue, &auto_start_item?/1), do: :queued, else: :idle

      status ->
        status
    end
  end

  defp activity_of(state), do: activity_of(state, agent_status(state))

  defp activity_of(state, status) do
    cond do
      state.activity ->
        activity_view(state.activity, state)

      status in [:running, :stopping] and state.started ->
        %{"turn" => DateTime.to_iso8601(state.started), "turn_id" => state[:turn_id]}

      true ->
        nil
    end
  end

  defp agent_status(%{stopping: true}), do: :stopping

  defp agent_status(state) do
    draining = Map.get(state, :draining, %{})

    cond do
      state.port || state.guard || state.screening || state.routing -> :running
      map_size(draining) > 0 and Enum.any?(state.queue, &auto_start_item?/1) -> :running
      true -> :idle
    end
  end

  @impl GenServer
  def handle_call(message, from, state) do
    message |> dispatch_call(from, state) |> publish()
  rescue
    _ -> {:stop, :agent_failure, {:error, :agent_failure}, state}
  catch
    _, _ -> {:stop, :agent_failure, {:error, :agent_failure}, state}
  end

  defp dispatch_call({:comment, %{"kind" => "pin"} = attrs, text}, _from, state) do
    project = Projects.get!(state.slug)
    actor = %Clay.MCP.LocalActor{project_id: project.id, tenant_id: project.tenant_id}

    with false <- hosted?(),
         :ok <- Clay.Allowance.access(project),
         {:ok, text} <- Comments.clean(text),
         {:ok, text} <- Comments.clean(without_key(text, state.comment_key)),
         {:ok, pin} <- Comments.pin(actor, project, attrs),
         nil <- existing_pin(project, pin["client_id"]) do
      idle? = agent_status(state) == :idle

      comment = %{
        text: text,
        pin: pin,
        label: "Pinned parts",
        path: pin["crop"],
        area_id: nil,
        area_name: nil,
        state: if(idle?, do: :next, else: :waiting),
        handed: false,
        ref: comment_ref()
      }

      if not idle? and Clay.Screening.chat_enabled?() do
        {message, images} = comment_message(project, comment)

        case accept_message(project, message, images, state) do
          {:reply, :ok, updated, timeout} -> {:reply, {:ok, :sent}, updated, timeout}
          other -> other
        end
      else
        entry =
          Chat.append(project, :pad_comment,
            text: text,
            pin: pin,
            label: comment.label,
            path: comment.path,
            state: Atom.to_string(comment.state)
          )

        comment = Map.put(comment, :id, entry["id"])
        {:reply, {:ok, entry}, %{state | comments: state.comments ++ [comment]}, timeout(state)}
      end
    else
      %{} = entry -> {:reply, {:ok, entry}, state, timeout(state)}
      true -> {:reply, {:error, :unavailable}, state, timeout(state)}
      {:error, reason} -> {:reply, {:error, reason}, state, timeout(state)}
    end
  end

  defp dispatch_call({:comment, item, text}, _from, state) do
    project = Projects.get!(state.slug)
    id = if is_map(item), do: Map.get(item, "id"), else: item

    with false <- hosted?(),
         :ok <- Clay.Allowance.access(project),
         {:ok, text} <- Comments.clean(text),
         {:ok, text} <- Comments.clean(without_key(text, state.comment_key)),
         {:ok, id} <- Ecto.UUID.cast(id),
         %{} = item <- Chat.pad_item(project, id) do
      comment = %{
        text: text,
        label: if(is_binary(item["text"]), do: without_key(item["text"], state.comment_key)),
        path: comment_picture(project, item),
        area_id: item["area_id"],
        area_name:
          if(is_binary(item["area_name"]), do: without_key(item["area_name"], state.comment_key)),
        state: :waiting,
        handed: false,
        ref: comment_ref()
      }

      if Clay.Screening.chat_enabled?() or agent_status(state) == :idle do
        {message, images} = comment_message(project, comment)

        case accept_message(project, message, images, state) do
          {:reply, :ok, state, timeout} -> {:reply, {:ok, :sent}, state, timeout}
          other -> other
        end
      else
        entry =
          Chat.append(project, :pad_comment,
            item: item["id"],
            text: text,
            label: comment.label,
            path: comment.path,
            area_id: comment.area_id,
            area_name: comment.area_name,
            state: "waiting"
          )

        comment = Map.put(comment, :id, entry["id"])
        state = %{state | comments: state.comments ++ [comment]}
        {:reply, {:ok, entry}, state, timeout(state)}
      end
    else
      true ->
        {:reply, {:error, :unavailable}, state, timeout(state)}

      nil ->
        {:reply, {:error, "That working item is not in this project."}, state, timeout(state)}

      :error ->
        {:reply, {:error, "That working item is not in this project."}, state, timeout(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state, timeout(state)}
    end
  end

  defp dispatch_call(:take_comments, _from, %{port: port} = state) when is_port(port) do
    {updated, taken} =
      Enum.map_reduce(state.comments, [], fn comment, taken ->
        if not comment.handed and comment.state == :waiting do
          {%{comment | handed: true}, taken ++ [comment]}
        else
          {comment, taken}
        end
      end)

    {:reply, {state.comment_key, taken}, %{state | comments: updated}, timeout(state)}
  end

  defp dispatch_call(:take_comments, _from, state),
    do: {:reply, nil, state, timeout(state)}

  defp dispatch_call({:deliver_proposal, text, images}, _from, state) do
    cond do
      agent_status(state) != :idle ->
        {:reply, :ok, state, timeout(state)}

      Enum.any?(state.queue, &auto_start_item?/1) ->
        project = Projects.get!(state.slug)
        Clay.Proposals.queued(project)
        {:reply, :ok, state, timeout(state)}

      true ->
        project = Projects.get!(state.slug)

        case Clay.Allowance.access(project) do
          :ok ->
            deliver_proposal_message(project, text, images, state)

          {:error, reason} ->
            {:reply, {:error, reason}, state, timeout(state)}
        end
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:reply, {:error, {:database, error, __STACKTRACE__}}, state, timeout(state)}
  end

  defp dispatch_call({:message, text, images}, from, state),
    do: dispatch_call({:message, text, images, nil, []}, from, state)

  defp dispatch_call({:message, text, images, context}, from, state),
    do: dispatch_call({:message, text, images, context, []}, from, state)

  defp dispatch_call({:answer, text, repick}, from, state) do
    case Clay.Proposals.answer_closed(Projects.get!(state.slug), repick) do
      nil -> dispatch_call({:message, text, [], nil, []}, from, state)
      reason -> {:reply, {:error, {:closed, reason}}, state, timeout(state)}
    end
  end

  defp dispatch_call({:message, text, images, context, opts}, _from, state) do
    project = Projects.get!(state.slug)

    case Clay.Allowance.access(project) do
      :ok ->
        {text, images} = prepend_next_pins(state, project, text, images)
        accept_message(project, text, images, state, context, opts)

      {:error, reason} ->
        {:reply, {:error, reason}, state, timeout(state)}
    end
  end

  defp dispatch_call({:interrupt_and_send, text, images, context}, _from, state) do
    project = Projects.get!(state.slug)

    case Clay.Allowance.access(project) do
      :ok ->
        {text, images} = prepend_next_pins(state, project, text, images)
        prompt = if context, do: text <> "\n\n" <> context, else: text

        cond do
          Clay.Screening.chat_enabled?() ->
            state =
              cond do
                is_pid(state.port) ->
                  state =
                    state
                    |> flush_draft()
                    |> cancel_screening()
                    |> cancel_routing()
                    |> pause_queue()

                  Turn.stop(state.port)
                  %{state | stopping: true}

                agent_status(state) != :idle ->
                  cancel_local_turn(state, announce_idle?: false, accelerate?: true)

                true ->
                  pause_queue(state)
              end

            accept_message(project, text, images, state, context, mode: :queue)

          is_pid(state.port) ->
            Chat.begin_turn(project)

            entry =
              Chat.append(project, :user,
                text: text,
                images: images,
                queued: true,
                delivery_state: "queued"
              )

            {item, state} =
              next_queue_item(state, entry["id"], text, prompt, images, context,
                state: :queued,
                auto_start: true
              )

            state =
              state
              |> flush_draft()
              |> cancel_screening()
              |> cancel_routing()
              |> pause_queue()

            state = %{state | pending_interrupt_send: item, stopping: true}
            announce(state, :stopping)
            Turn.stop(state.port)
            {:reply, :ok, sync_queue(state), timeout(state)}

          true ->
            state =
              if agent_status(state) != :idle do
                cancel_local_turn(state, announce_idle?: false, accelerate?: true)
              else
                pause_queue(state)
              end

            Chat.begin_turn(project)
            draining? = map_size(state.draining) > 0

            fields =
              [text: text, images: images, queued: draining?] ++
                if(draining?, do: [delivery_state: "queued"], else: [])

            entry = Chat.append(project, :user, fields)

            state =
              queue_message(state, text, images, entry["id"],
                prompt: prompt,
                context: context,
                state: :queued,
                auto_start: true,
                front: true
              )

            if map_size(state.draining) > 0 and is_nil(state.port) do
              announce(state, :running)
            end

            {:reply, :ok, state, timeout(state)}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state, timeout(state)}
    end
  rescue
    _ -> submission_failed(state)
  catch
    _, _ -> submission_failed(state)
  end

  defp dispatch_call({:edit_queued, message_id, new_text}, _from, state) do
    trimmed = String.trim(new_text)

    if trimmed == "" do
      {:reply, {:error, :empty}, state, timeout(state)}
    else
      case take_queued(state.queue, message_id) do
        {item, before_items, after_items} ->
          prompt = if item.context, do: trimmed <> "\n\n" <> item.context, else: trimmed
          updated = %{item | text: trimmed, prompt: prompt}
          project = Projects.get!(state.slug)

          Chat.append(project, :message_state,
            message: message_id,
            state: Atom.to_string(updated.state),
            text: trimmed
          )

          state = %{state | queue: before_items ++ [updated | after_items]} |> sync_queue()
          {:reply, {:ok, updated}, state, timeout(state)}

        :error ->
          {:reply, {:error, :not_queued}, state, timeout(state)}
      end
    end
  end

  defp dispatch_call({:cancel_queued, message_id}, _from, state) do
    case take_queued(state.queue, message_id) do
      {item, before_items, after_items} ->
        project = Projects.get!(state.slug)
        Chat.append(project, :message_state, message: message_id, state: "cancelled")
        state = %{state | queue: before_items ++ after_items} |> sync_queue()
        {:reply, {:ok, item.text}, state, timeout(state)}

      :error ->
        {:reply, {:error, :not_queued}, state, timeout(state)}
    end
  end

  defp dispatch_call({:steer_queued, message_id}, _from, state) do
    with true <- steerable?(state),
         {item, before_items, after_items} <- take_queued(state.queue, message_id) do
      project = Projects.get!(state.slug)
      Chat.append(project, :message_state, message: message_id, state: "sending")
      state = %{state | queue: before_items ++ after_items}
      state = steer_item(state, project, item) |> sync_queue()
      {:reply, :ok, state, timeout(state)}
    else
      false -> {:reply, {:error, :unavailable}, state, timeout(state)}
      :error -> {:reply, {:error, :not_queued}, state, timeout(state)}
    end
  end

  defp dispatch_call({:send_queued_now, message_id}, _from, state) do
    project = Projects.get!(state.slug)

    with :ok <- Clay.Allowance.access(project),
         {item, before_items, after_items} <- take_queued(state.queue, message_id) do
      state = %{state | queue: before_items ++ after_items}

      cond do
        is_pid(state.port) ->
          state =
            state
            |> flush_draft()
            |> cancel_screening()
            |> cancel_routing()
            |> pause_queue()

          promoted = %{item | state: :queued, auto_start: true}
          state = %{state | pending_interrupt_send: promoted, stopping: true}
          announce(state, :stopping)
          Turn.stop(state.port)
          {:reply, :ok, sync_queue(state), timeout(state)}

        true ->
          state =
            if agent_status(state) != :idle do
              cancel_local_turn(state, announce_idle?: false, accelerate?: true)
            else
              pause_queue(state)
            end

          promoted = %{item | state: :queued, auto_start: true}

          if item.state == :declined do
            Chat.append(project, :message_state, message: item.id, state: "queued")
          end

          state = %{state | queue: [promoted | state.queue]} |> sync_queue() |> maybe_start()

          if map_size(state.draining) > 0 and is_nil(state.port) do
            announce(state, :running)
          end

          {:reply, :ok, state, timeout(state)}
      end
    else
      :error -> {:reply, {:error, :not_queued}, state, timeout(state)}
      {:error, reason} -> {:reply, {:error, reason}, state, timeout(state)}
    end
  end

  defp dispatch_call(:continue, _from, state) do
    project = Projects.get!(state.slug)

    with %{"prompt" => _} = pause <- project.allowance_pause,
         true <- agent_status(state) == :idle,
         {:ok, _} <- allowance_checkpoint(project),
         {:ok, project} <- Clay.Allowance.resume(project) do
      result =
        accept_message(
          project,
          continue_prompt(pause),
          pause["images"] || [],
          %{state | fit_carry: {:carry, FitClaims.load_turn(pause["fit"])}}
        )

      case result do
        {:reply, :ok, _, _} ->
          result

        {:reply, error, state, timeout} ->
          Projects.update(Projects.get!(project.id), allowance_pause: pause)
          {:reply, error, %{state | fit_carry: nil}, timeout}
      end
    else
      _ -> {:reply, {:error, :cannot_continue}, state, timeout(state)}
    end
  end

  defp dispatch_call({:release, decision_id, message_id}, _from, state) do
    project = Projects.get!(state.slug)

    with :ok <- still_released(decision_id),
         :ok <- not_sent_again(project, decision_id, message_id),
         :ok <- Clay.Allowance.access(project),
         {:ok, entry} <- Chat.publish(project, message_id) do
      Chat.append(project, :screening_released, decision: decision_id)
      Chat.begin_turn(project)
      state = route_or_queue(state, entry["text"], entry["images"] || [], entry["id"])
      {:reply, :ok, state, timeout(state)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state, timeout(state)}
    end
  end

  defp dispatch_call({:decline_template, offer_id}, _from, state) do
    project = Projects.get!(state.slug)
    history = Chat.history(project)
    offer = Enum.find(history, &(&1["kind"] == "template" and &1["id"] == offer_id))

    with %{"prompt" => prompt} <- offer,
         true <- TemplateRouter.open_offer?(history, offer_id),
         :idle <- agent_status(state),
         :ok <- Clay.Allowance.access(project) do
      TemplateRouter.answered(:declined, offer["template"])
      Chat.begin_turn(project)
      state = queue_message(state, prompt, [])
      {:reply, :ok, state, timeout(state)}
    else
      :running -> {:reply, {:error, :busy}, state, timeout(state)}
      {:error, reason} -> {:reply, {:error, reason}, state, timeout(state)}
      _ -> {:reply, {:error, :settled}, state, timeout(state)}
    end
  end

  # A message admission held back leaves the agent idle inside, so
  # `maybe_start/1` admits it when a slot frees. The reply says it waits, so a
  # pick claim does not copy the fork past it.
  defp dispatch_call(:status, _from, state),
    do: {:reply, status_of(state), state, timeout(state)}

  defp dispatch_call(:reset, _from, state) do
    project = Projects.get!(state.slug)
    state = state |> drop_comments() |> cancel_screening() |> cancel_routing()

    for item <- state.queue,
        is_map(item) and is_binary(item.id) and not Map.get(item, :carried_comment, false) do
      Chat.append(project, :message_state, message: item.id, state: "cancelled")
    end

    for steer <- state.steers, is_binary(steer.id) do
      Chat.append(project, :message_state, message: steer.id, state: "cancelled")
    end

    for {port, drain} <- state.draining do
      cancel_drain_timers(drain)
      Clay.Process.terminate(port)
      Clay.Process.close(port)
    end

    if state.port, do: kill(state.port)

    if state.guard do
      Task.shutdown(state.guard, :brutal_kill)
      Guard.interrupt(state.guard_job)
    end

    state = %{state | queue: [], steers: [], draining: %{}, pending_interrupt_send: nil}

    state =
      if is_pid(state.port),
        do: idle(drop_turn(state)),
        else: finish(%{state | guard: nil}, guard: false)

    state = sync_queue(state)
    forget_session(state.slug)
    {:reply, :ok, state}
  end

  defp prepend_next_pins(state, project, text, images) do
    pins = Enum.filter(state.comments, &(Map.get(&1, :pin) != nil and &1.state == :next))

    Enum.reduce(Enum.reverse(pins), {text, images}, fn pin, {body, pictures} ->
      {note, crop} = comment_message(project, pin)
      {note <> "\n\n" <> body, crop ++ pictures}
    end)
  end

  defp take_queued(queue, message_id) do
    case Enum.split_while(queue, &(&1.id != message_id or &1.carried_comment)) do
      {before_items, [item | after_items]} -> {item, before_items, after_items}
      _ -> :error
    end
  end

  # The operator page undoes a release whose call failed or timed out; a late
  # call must not send it on after that.
  defp still_released(decision_id) do
    if Clay.Screening.released?(decision_id), do: :ok, else: {:error, :not_released}
  end

  # The hold card tells the person to send it again. The copy may have gone
  # through, or been stopped too and released first; either way the request
  # already reached Clay and must not run twice.
  defp not_sent_again(project, decision_id, message_id) do
    case Chat.private_entry(project, message_id) do
      nil ->
        {:error, :not_found}

      held ->
        if Chat.sent_again?(project, held) or Clay.Screening.copy_released?(decision_id),
          do: {:error, :sent_again},
          else: :ok
    end
  end

  # A hosted pause saved no revision: the worker's last checkpoint holds the files.
  defp continue_prompt(%{"hosted" => true, "prompt" => prompt}),
    do: "Continue this change from where the last turn left the files:\n\n" <> prompt

  defp continue_prompt(%{"prompt" => prompt}),
    do: "Continue this change from the saved revision:\n\n" <> prompt

  # A hosted project's files are the worker's checkpoint, not a History revision.
  defp allowance_checkpoint(project, baseline \\ nil) do
    cond do
      hosted?() ->
        {:ok, nil}

      baseline ->
        result = History.checkpoint_turn(project, baseline, "Allowance checkpoint")

        result =
          if result == :unchanged,
            do: History.checkpoint(project, "Allowance checkpoint", "agent"),
            else: result

        saved_checkpoint(result, project)

      true ->
        History.checkpoint(project, "Allowance checkpoint", "agent") |> saved_checkpoint(project)
    end
  end

  defp saved_checkpoint({:ok, revision}, _project), do: {:ok, revision}
  defp saved_checkpoint(:unchanged, project), do: {:ok, hd(History.list(project))}
  defp saved_checkpoint(error, _project), do: error

  defp deliver_proposal_message(project, text, images, state) do
    if Clay.Screening.chat_enabled?() do
      accept_message(project, text, images, state)
    else
      entry =
        case existing_user_entry(project) do
          %{} = existing ->
            existing

          nil ->
            Chat.begin_turn(project)
            Chat.append(project, :user, text: text, images: images, queued: false)
        end

      {item, queued_state} =
        next_queue_item(state, entry["id"], text, text, images, nil,
          state: :queued,
          auto_start: true
        )

      case Clay.Proposals.Queue.admit(project) do
        true ->
          started_state =
            try do
              begin_message(queued_state, [item], state.queue)
            rescue
              error in [DBConnection.ConnectionError, Postgrex.Error] ->
                Clay.Proposals.Queue.release(project.id)
                reraise error, __STACKTRACE__
            end

          {:reply, :ok, started_state, timeout(started_state)}

        false ->
          waiting_state = %{queued_state | queue: queued_state.queue ++ [item]} |> sync_queue()

          try do
            Clay.Proposals.queued(project)
            {:reply, :ok, waiting_state, timeout(waiting_state)}
          rescue
            error in [DBConnection.ConnectionError, Postgrex.Error] ->
              {:reply, {:error, {:database, error, __STACKTRACE__}}, waiting_state,
               timeout(waiting_state)}
          end

        {:error, :expired} ->
          Chat.notify_transient(project,
            text: "This proposal copy expired. Start another comparison in its original project.",
            level: "error"
          )

          {:reply, :ok, sync_queue(state), timeout(state)}
      end
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:reply, {:error, {:database, error, __STACKTRACE__}}, state, timeout(state)}

    _ ->
      submission_failed(state)
  catch
    _, _ ->
      submission_failed(state)
  end

  defp existing_user_entry(project) do
    project
    |> Chat.history(20)
    |> Enum.find(&(&1["kind"] == "user"))
  end

  defp accept_message(project, text, images, state, context \\ nil, opts \\ []) do
    prompt = if context, do: text <> "\n\n" <> context, else: text
    mode = Keyword.get(opts, :mode, :auto)

    if Clay.Screening.chat_enabled?() do
      case Chat.append_private(project,
             text: text,
             images: images,
             queued: agent_status(state) != :idle
           ) do
        {:ok, entry} ->
          Chat.begin_turn(project)
          state = %{state | screen_queue: state.screen_queue ++ [{prompt, images, entry["id"]}]}
          {:reply, :ok, start_screening(state), timeout(state)}

        {:error, :history_not_saved} ->
          submission_failed(state)
      end
    else
      Chat.begin_turn(project)
      busy? = agent_status(state) != :idle or map_size(state.draining) > 0
      steer? = mode != :queue and steerable?(state)

      fields =
        cond do
          steer? -> [text: text, images: images, queued: true, delivery_state: "sending"]
          busy? -> [text: text, images: images, queued: true, delivery_state: "queued"]
          true -> [text: text, images: images, queued: false]
        end

      entry = Chat.append(project, :user, fields)

      state =
        cond do
          steer? ->
            {item, state} =
              next_queue_item(state, entry["id"], text, prompt, images, context,
                state: :queued,
                auto_start: true
              )

            state |> steer_item(project, item) |> sync_queue()

          busy? ->
            state =
              queue_message(state, text, images, entry["id"],
                prompt: prompt,
                context: context,
                state: :queued,
                auto_start: true
              )

            if map_size(state.draining) > 0 and is_nil(state.port) do
              announce(state, :running)
            end

            state

          true ->
            # Idle: if paused items sit in the queue from a previous Stop, run this new message ahead of them.
            route_or_queue(state, text, images, entry["id"],
              prompt: prompt,
              context: context,
              state: :queued,
              auto_start: true,
              front: state.queue != []
            )
        end

      {:reply, :ok, state, timeout(state)}
    end
  rescue
    _ -> submission_failed(state)
  catch
    _, _ -> submission_failed(state)
  end

  # A local turn whose runtime takes input mid-turn and is still going.
  defp steerable?(%{port: port, stopping: false, done: false} = state) when is_port(port) do
    cond do
      is_map(state.sdk) -> true
      is_map(state.codex) -> Clay.Agent.Codex.Turn.steerable?(state.codex)
      true -> false
    end
  end

  defp steerable?(_state), do: false

  # The runtime gets the message now and confirms taking it later; until then
  # it waits in steers as :sending. Only runtime acceptance marks it :accepted;
  # a refusal or turn end marks it :declined.
  defp steer_item(state, project, item) do
    ref = Ecto.UUID.generate()

    steer = %{
      ref: ref,
      id: item.id,
      text: item.text,
      prompt: item.prompt,
      images: item.images,
      context: item.context,
      seq: item.seq
    }

    state = %{state | steers: state.steers ++ [steer]}

    if is_map(state.sdk) do
      case Launch.send_line(state.port, Claude.steer(item.prompt, item.images, ref)) do
        :ok -> state
        _ -> decline_steer(state, ref)
      end
    else
      codex_event(
        state,
        {:steer, Clay.Agent.Codex.steer_input(project, item.prompt, item.images), ref}
      )
    end
  end

  defp accept_steer(state, ref) do
    case Enum.split_with(state.steers, &(&1.ref == ref)) do
      {[steer], steers} ->
        if is_binary(steer.id) do
          Chat.append(Projects.get!(state.slug), :message_state,
            message: steer.id,
            state: "accepted"
          )
        end

        %{state | steers: steers} |> sync_queue()

      _ ->
        state
    end
  end

  defp decline_steer(state, ref, opts \\ []) do
    case Enum.split_with(state.steers, &(&1.ref == ref)) do
      {[steer], steers} ->
        project = Projects.get!(state.slug)

        if is_binary(steer.id) do
          Chat.append(project, :message_state, message: steer.id, state: "declined")
        end

        auto_start = Keyword.get(opts, :auto_start, not state.stopping)

        if Keyword.get(opts, :drop?, false) do
          %{state | steers: steers} |> sync_queue()
        else
          {item, state} =
            next_queue_item(
              %{state | steers: steers},
              steer.id,
              steer.text,
              steer.prompt,
              steer.images,
              steer.context,
              seq: steer.seq,
              state: :declined,
              auto_start: auto_start
            )

          state = %{state | queue: insert_by_seq(state.queue, item)} |> sync_queue()
          if auto_start, do: maybe_start(state), else: state
        end

      _ ->
        state
    end
  end

  defp decline_steers(state, project, opts) do
    auto_start = Keyword.get(opts, :auto_start, not state.stopping)
    drop? = Keyword.get(opts, :drop?, false)

    Enum.reduce(state.steers, %{state | steers: []}, fn steer, acc ->
      if is_binary(steer.id) do
        Chat.append(project, :message_state, message: steer.id, state: "declined")
      end

      if drop? do
        acc
      else
        {item, acc} =
          next_queue_item(
            acc,
            steer.id,
            steer.text,
            steer.prompt,
            steer.images,
            steer.context,
            seq: steer.seq,
            state: :declined,
            auto_start: auto_start
          )

        %{acc | queue: insert_by_seq(acc.queue, item)}
      end
    end)
  end

  defp insert_by_seq(queue, item) do
    {before_items, after_items} = Enum.split_while(queue, &(&1.seq <= item.seq))
    before_items ++ [item | after_items]
  end

  defp submission_failed(state) do
    Chat.notify_transient(state.slug,
      text: "Could not save your request. No agent turn started. Please try again.",
      level: "error"
    )

    announce(state, agent_status(state))
    {:reply, {:error, :history_not_saved}, state, timeout(state)}
  end

  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, state} -> {:state, Map.take(state, [:slug])}
      {:log, _} -> {:log, []}
      {key, _} when key in [:message, :reason] -> {key, :redacted}
      item -> item
    end)
  end

  @impl GenServer
  def handle_info(message, state) do
    message |> dispatch_info(state) |> publish()
  rescue
    _ -> {:stop, :agent_failure, state}
  catch
    _, _ -> {:stop, :agent_failure, state}
  end

  defp dispatch_info({:flush_draft, token}, %{draft_timer: {_, token}} = state),
    do: {:noreply, flush_draft(state), timeout(state)}

  defp dispatch_info({:flush_draft, _}, state), do: {:noreply, state, timeout(state)}

  defp dispatch_info({:project, kind}, state)
       when kind in [:changed, :renamed, :agent_changed] do
    {:noreply, %{state | project: Projects.get!(state.slug)}, timeout(state)}
  end

  defp dispatch_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    cond do
      not state.stopping and due?(state) ->
        {:noreply, deadline_stop(state)}

      byte_size(state.partial) + byte_size(chunk) > Clay.Process.agent_line() ->
        {:noreply, stop_active(state, "The agent stdout line limit was exceeded.")}

      true ->
        {:noreply, %{state | partial: state.partial <> chunk, active_at: now()}}
    end
  end

  defp dispatch_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    cond do
      not state.stopping and due?(state) ->
        {:noreply, deadline_stop(state)}

      byte_size(state.partial) + byte_size(chunk) > Clay.Process.agent_line() ->
        {:noreply, stop_active(state, "The agent stdout line limit was exceeded.")}

      true ->
        line = state.partial <> chunk
        state = %{state | partial: "", active_at: now()}

        state =
          if state.codex do
            case Jason.decode(line) do
              {:ok, %{} = frame} -> codex_event(state, frame)
              _ -> Enum.reduce(Backend.decode_line(state.backend, line), state, &act/2)
            end
          else
            Enum.reduce(Backend.decode_line(state.backend, line), state, &act/2)
          end

        {:noreply, state}
    end
  end

  defp dispatch_info({port, {:data, {:noeol, chunk}}}, %{draining: draining} = state)
       when is_map_key(draining, port) do
    drain = Map.fetch!(draining, port)

    if byte_size(drain.partial) + byte_size(chunk) > Clay.Process.agent_line() do
      Clay.Process.kill_now(port)
      {:noreply, finish_drain(state, port), timeout(state)}
    else
      drain = %{drain | partial: drain.partial <> chunk}
      {:noreply, %{state | draining: Map.put(draining, port, drain)}, timeout(state)}
    end
  end

  defp dispatch_info({port, {:data, {:eol, chunk}}}, %{draining: draining} = state)
       when is_map_key(draining, port) do
    drain = Map.fetch!(draining, port)

    if byte_size(drain.partial) + byte_size(chunk) > Clay.Process.agent_line() do
      Clay.Process.kill_now(port)
      {:noreply, finish_drain(state, port), timeout(state)}
    else
      line = drain.partial <> chunk
      drain = %{drain | partial: ""}
      state = %{state | draining: Map.put(draining, port, drain)}
      state = drain_line(state, port, line)
      {:noreply, state, timeout(state)}
    end
  end

  defp dispatch_info({port, {:exit_status, _status}}, %{draining: draining} = state)
       when is_map_key(draining, port) do
    {:noreply, finish_drain(state, port), timeout(state)}
  end

  defp dispatch_info({:codex_event, port, event}, %{draining: draining} = state)
       when is_map_key(draining, port) do
    {:noreply, drain_codex_event(state, port, event), timeout(state)}
  end

  defp dispatch_info({:drain_escalate, port}, %{draining: draining} = state)
       when is_map_key(draining, port) do
    drain = Map.fetch!(draining, port)

    if is_map(drain.sdk),
      do: Clay.Process.interrupt(port),
      else: Clay.Process.terminate(port)

    kill_timer = Process.send_after(self(), {:drain_kill, port}, teardown_kill_grace())
    drain = %{drain | timers: [kill_timer | drain.timers]}
    {:noreply, %{state | draining: Map.put(draining, port, drain)}, timeout(state)}
  end

  defp dispatch_info({:drain_kill, port}, %{draining: draining} = state)
       when is_map_key(draining, port) do
    Clay.Process.kill_now(port)
    {:noreply, finish_drain(state, port), timeout(state)}
  end

  defp dispatch_info(
         :follow_title,
         %{port: nil, guard: nil, screening: nil, routing: nil, queue: [], draining: draining} =
           state
       )
       when map_size(draining) == 0 do
    project = Projects.get!(state.slug)

    if project.move_folder and not Enum.any?(Jobs.list(project.id), &(&1.status == :running)),
      do: Namer.move_folder(project)

    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({:turn_deadline, _}, %{stopping: true} = state), do: {:noreply, state}

  # The timer fires at the plain limit. Time waited inside Clay's tools moves the
  # stop later, and a call still running keeps moving it until the cap.
  defp dispatch_info({:turn_deadline, deadline}, %{deadline: deadline} = state) do
    if due?(state) do
      {:noreply, deadline_stop(state), @idle_shutdown}
    else
      left = deadline + TurnClock.credit(state.clock, now(), clay_wait_cap()) - now()
      timer = Process.send_after(self(), {:turn_deadline, deadline}, max(left, 100))
      {:noreply, %{state | timer: timer}}
    end
  end

  defp dispatch_info({:tool_wait, edge, turn, at}, state) do
    state =
      cond do
        is_nil(turn) or state[:turn_id] != turn -> state
        edge == :enter -> %{state | clock: TurnClock.enter(state.clock, at)}
        edge == :leave -> %{state | clock: TurnClock.leave(state.clock, at)}
      end

    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({:quiet_check, port}, %{port: port, stopping: true} = state),
    do: {:noreply, state}

  defp dispatch_info({:quiet_check, port}, %{port: port} = state) when is_port(port) do
    limit = quiet_limit(state)

    cond do
      # The CLI prints nothing while it waits on background work; the turn's
      # deadline still bounds the wait.
      state.background > 0 ->
        {:noreply, check_quiet(%{state | active_at: now()})}

      now() - state.active_at < limit ->
        {:noreply, check_quiet(state)}

      state.replied ->
        state = replied_stop(state)
        {:noreply, state, timeout(state)}

      true ->
        {:noreply, quiet_stop(state, limit), @idle_shutdown}
    end
  end

  defp dispatch_info({port, {:exit_status, status}}, %{port: port} = state) do
    state =
      if state.codex && not state.done && not state.stopping && status not in [124, 125],
        do: codex_event(state, {:exit, status}),
        else: state

    if state.stopping do
      Chat.append(Projects.get!(state.slug), :status, text: "Stopped.", level: "info")
      {:noreply, finish(state, guard: false), timeout(state)}
    else
      if status in [124, 125] do
        message =
          if status == 124,
            do: "The agent turn timed out.",
            else: "The agent stdout limit was exceeded."

        {:noreply, if(status == 124, do: deadline_stop(state), else: stop_active(state, message)),
         @idle_shutdown}
      else
        if status != 0 and not state.done do
          Chat.append(Projects.get!(state.slug), :status,
            text: "The agent exited (status #{status}).",
            level: "error"
          )
        end

        {:noreply, finish(state), timeout(state)}
      end
    end
  end

  defp dispatch_info({ref, result}, %{screening: {%Task{ref: ref}, text, images}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | screening: nil}

    state =
      case result do
        {:ok, %{action: "allow", message_id: message_id}} ->
          Chat.publish(Projects.get!(state.slug), message_id)
          route_or_queue(state, text, images, message_id)

        result ->
          hold_screened_request(state, result)
      end

    state = start_screening(state)
    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({:DOWN, ref, :process, _, _}, %{screening: {%Task{ref: ref}, _, _}} = state) do
    state =
      state |> Map.put(:screening, nil) |> hold_screened_request(:crashed) |> start_screening()

    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({ref, outcome}, %{routing: {%Task{ref: ref}, text}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | routing: nil}

    # Only a message still on its own gets an offer. Once another was sent,
    # queued or still being screened, this one goes to the agent too.
    state =
      case {outcome, state} do
        {{:template, entry, score}, %{queue: [], screening: nil, screen_queue: []}} ->
          offer_template(state, text, entry, score)

        _ ->
          queue_message(state, text, [], nil, front: true)
      end

    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({:DOWN, ref, :process, _, _}, %{routing: {%Task{ref: ref}, text}} = state) do
    state = queue_message(%{state | routing: nil}, text, [], nil, front: true)
    {:noreply, state, timeout(state)}
  end

  # The hosted turn reached the worker: its next turn resumes the same thread.
  defp dispatch_info({Turn, pid, :dispatched}, %{port: pid} = state) do
    project = Projects.get!(state.slug)

    unless project.agent_sessions["codex"],
      do:
        Projects.update(project,
          agent_sessions: Map.put(project.agent_sessions, "codex", "worker")
        )

    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({Turn, pid, {:ended, _reason, deadline}}, %{port: pid} = state) do
    stopped? = state.stopping
    pending = state.pending_interrupt_send
    state = drop_turn(%{state | pending_interrupt_send: nil})

    state =
      cond do
        deadline == :turn ->
          pause_allowance(state, "wall_time")

        deadline == :lease ->
          pause_allowance(state, "session_lease")

        stopped? ->
          Chat.append(Projects.get!(state.slug), :status, text: "Stopped.", level: "info")

          state =
            if pending,
              do: %{state | queue: [pending | state.queue]},
              else: pause_queue(state)

          idle(%{state | stopping: true})

        true ->
          idle(state)
      end

    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({:DOWN, ref, :process, _pid, _reason}, %{turn_ref: ref} = state) do
    Chat.append(Projects.get!(state.slug), :status,
      text: "The turn was interrupted. Your messages are saved. Send a message to continue.",
      level: "error"
    )

    state = idle(%{state | port: nil, turn_ref: nil, stopping: false})
    {:noreply, state, timeout(state)}
  end

  defp dispatch_info({ref, _outcome}, %{guard: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, settle(%{state | guard: nil, guard_job: nil}), timeout(state)}
  end

  defp dispatch_info({:DOWN, ref, :process, _pid, _reason}, %{guard: %Task{ref: ref}} = state) do
    Guard.interrupt(state.guard_job)
    {:noreply, settle(%{state | guard: nil, guard_job: nil}), timeout(state)}
  end

  # Advice holds the turn only briefly: past the hold the turn ends, and the
  # check carries on as its visible job.
  defp dispatch_info({:guard_hold, ref}, %{guard: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, settle(%{state | guard: nil, guard_job: nil}), timeout(state)}
  end

  defp dispatch_info(
         :timeout,
         %{port: nil, guard: nil, screening: nil, routing: nil, queue: [], draining: draining} =
           state
       )
       when map_size(draining) == 0,
       do: {:stop, :normal, state}

  defp dispatch_info({:codex_event, port, event}, %{port: port, codex: %{}} = state),
    do: {:noreply, codex_event(state, event), timeout(state)}

  defp dispatch_info({:codex_event, _port, _event}, state), do: {:noreply, state, timeout(state)}

  # Stop asked a protocol turn to interrupt and it hasn't ended: SIGINT.
  defp dispatch_info({:interrupt_fallback, port}, %{port: port} = state) when is_port(port) do
    Clay.Process.interrupt(port)
    {:noreply, state}
  end

  defp dispatch_info(_msg, state), do: {:noreply, state, timeout(state)}

  defp timeout(%{port: nil, guard: nil, screening: nil, routing: nil} = state) do
    if map_size(Map.get(state, :draining, %{})) == 0, do: @idle_shutdown, else: :infinity
  end

  defp timeout(_), do: :infinity

  defp hold_screened_request(state, result) do
    project = Projects.get!(state.slug)

    if is_nil(state.port) and is_nil(state.guard) and state.screen_queue == [],
      do: Chat.end_turn(project)

    case result do
      {:ok, %{id: id, action: action, categories: categories}} ->
        Chat.append(project, :screening,
          decision: id,
          action: action,
          flagged: for({key, "flagged"} <- categories, do: key) |> Enum.sort()
        )

      _ ->
        Chat.notify(project,
          text:
            "This request is held for review. You can keep working with your files or send a different design request.",
          level: "error"
        )
    end

    Chat.broadcast(
      state.slug,
      {:agent,
       if(state.port || state.guard || state.screen_queue != [], do: :running, else: :idle)}
    )

    state
  end

  # ---- actions from the backend --------------------------------------------

  defp act({:session, id}, state) do
    project = Projects.get!(state.slug)
    name = state.usage_backend

    if project.agent_sessions[name] != id,
      do: Projects.update(project, agent_sessions: Map.put(project.agent_sessions, name, id))

    state
  end

  defp act({:delta, chunk}, state) do
    was_empty? = state.draft_text == ""
    text = state.draft_text <> chunk

    if was_empty? do
      Chat.broadcast(state.project.id, {:chat_draft, chunk})
    else
      Chat.broadcast(state.project.id, {:chat_delta, chunk})
    end

    timer = state.draft_timer || draft_timer(state.draft_delay)
    live(%{state | draft_text: text, draft_timer: timer}, {:delta, text})
  end

  defp act({:text, text}, state) do
    Narrator.hush(state.narrator)

    if String.trim(text) != "" do
      state = clear_draft(state)
      Chat.reply(state.project, text)

      Clay.Workpad.studio_cast(Clay.Workpad.studio_context(state.project), :reply, [], %{
        text: String.slice(text, 0, 1000)
      })

      %{state | reply: text, first_reply: state.first_reply || text}
    else
      state
    end
  end

  defp act({:tool, name, _}, state) when name in ["ToolSearch", "TodoWrite", "post_note"],
    do: state

  defp act({:call, "post_note", _}, state), do: %{state | note_call: true}
  defp act({:writing, "post_note"}, state), do: %{state | note_input: true}

  defp act({:writing, _} = action, state),
    do: live(%{state | note_input: false}, action)

  defp act({:input, _}, %{note_input: true} = state), do: state

  defp act({:tool, name, summary}, state) do
    Chat.append(Projects.get!(state.slug), :tool, name: name, summary: summary)
    live(%{state | asked: state.asked or name == "ask_user"}, {:tool, name, summary})
  end

  defp act({:result, text}, state) do
    state = confirm_comments(state, text)
    plain = Comments.strip(text)
    if not state.note_result and plain != "", do: Narrator.note(state.narrator, {:result, plain})
    %{state | note_result: false}
  end

  defp act({kind, _} = note, state) when kind == :thought do
    Narrator.note(state.narrator, note)
    state
  end

  defp act({:call, _name, _input} = note, state) do
    Narrator.note(state.narrator, note)
    %{state | note_call: false}
  end

  # A request to the model means the agent carries on after any reply.
  defp act({kind, _} = action, state) when kind in [:phase, :thinking, :retry],
    do: live(%{state | replied: false}, action)

  # A streaming file is worth a narration now and then (Activity.milestone/1).
  defp act({:input, _} = action, state) do
    state = live(state, action)

    case state.activity && Activity.milestone(state.activity) do
      {excerpt, activity} ->
        Narrator.note(state.narrator, {:writing, activity.target, excerpt})
        %{state | activity: activity}

      nil ->
        state
    end
  end

  defp act({:tool_open, id}, state) do
    notes = if state.note_call, do: MapSet.put(state.note_tools, id), else: state.note_tools

    state = %{
      state
      | open_tools: MapSet.put(state.open_tools, id),
        note_tools: notes,
        note_call: false,
        replied: false
    }

    if MapSet.member?(notes, id), do: state, else: live(state, {:tool_open, id})
  end

  defp act({:tool_closed, id}, state) do
    note? = MapSet.member?(state.note_tools, id)

    state = %{
      state
      | open_tools: MapSet.delete(state.open_tools, id),
        note_tools: MapSet.delete(state.note_tools, id),
        note_result: note?
    }

    if note?, do: state, else: live(state, {:tool_closed, id})
  end

  defp act({:tool_failed, id}, state), do: live(state, {:tool_failed, id})

  # Claude's SDK turn asks before a write or a shell command (Clay.Agent.Claude).
  defp act({:permission, request}, %{sdk: %{}} = state) do
    project = Projects.get!(state.slug)
    {line, decision} = Claude.permission(project, request)
    Launch.send_line(state.port, line)

    state = %{
      state
      | sdk: %{state.sdk | guard: Claude.guard_asked(state.sdk.guard, request["tool_use_id"])}
    }

    case decision do
      {:deny, reason} -> act({:denied, request["tool_name"], reason}, state)
      {:allow, _} -> state
    end
  end

  defp act({:settings, reply}, %{sdk: %{}, port: port} = state) when is_port(port) do
    case Claude.settings_check(state.sdk.settings, reply) do
      :ok ->
        Launch.send_line(port, %{clay: "go"})
        %{state | sdk: %{state.sdk | released: true}}

      {:stale, error} ->
        act({:done, error}, state)

      {:error, message} ->
        stop_active(state, message)
    end
  end

  defp act({:file_call, id, path}, %{sdk: %{}} = state),
    do: %{state | sdk: %{state.sdk | guard: Claude.guard_call(state.sdk.guard, id, path)}}

  defp act({:tool_ok, id}, %{sdk: %{}, port: port} = state) when is_port(port) do
    case Claude.unasked_main_write(Projects.get!(state.slug), state.sdk.guard, id) do
      nil -> state
      message -> stop_active(state, message)
    end
  end

  defp act({:background, count}, state), do: %{state | background: count}
  defp act(:replied, state), do: %{state | replied: true}
  defp act({:steered, ref}, state), do: accept_steer(state, ref)
  defp act({:steer_refused, ref}, state), do: decline_steer(state, ref)

  defp act({:consumed, refs}, state) do
    Enum.reduce(refs, state, &accept_steer(&2, &1))
  end

  # The same lines from a :cli turn, or after the turn's process is gone.
  defp act({kind, _}, state) when kind in [:permission, :settings, :tool_ok], do: state
  defp act({:file_call, _id, _path}, state), do: state

  defp act({:denied, tool, reason}, state) do
    Chat.append(Projects.get!(state.slug), :denied, tool: tool, reason: reason)
    live(state, {:denied, tool, reason})
  end

  defp act({:write, frame}, state) do
    Launch.send_line(state.port, frame)
    state
  end

  defp act({:timer, event, ms}, state) do
    Process.send_after(self(), {:codex_event, state.port, event}, ms)
    state
  end

  defp act(:close_input, state) do
    Clay.Process.close_input(state.port)
    state
  end

  defp act(:terminate, state) do
    Clay.Process.interrupt(state.port)
    state
  end

  defp act({:observe, _event}, state), do: state
  defp act(:interrupted, state), do: %{state | stopping: true}

  defp act({:codex_error, message}, state) do
    Chat.append(Projects.get!(state.slug), :status,
      text: "Agent error: #{message}",
      level: "error"
    )

    %{state | done: true}
  end

  defp act({:done, nil}, state), do: %{state | done: true}

  defp act(:plan_refused, state) do
    if state.plan_token, do: Clay.ChatGPT.refused(state.plan_token)
    state
  end

  defp act(
         {:usage, {:result, _} = scope, counts},
         %{stopping: true, backend: Clay.Agent.Claude} = state
       ) do
    report_usage(%{state | usage: Usage.put_stopped_turn(state.usage, scope, counts)})
  end

  defp act({:usage, scope, counts}, state) do
    state = report_usage(%{state | usage: Usage.put(state.usage, scope, counts)})

    if not state.stopping and allowance_ceiling?(state),
      do: pause_allowance(state, "cost"),
      else: state
  end

  defp act({:runtime, info}, state) do
    usage = Usage.put_runtime(state.usage, info)

    turn_choice =
      if is_map(state.turn_choice) do
        %{
          state.turn_choice
          | model: usage.choice.model,
            effort: usage.choice.effort,
            label:
              Catalog.label(state.turn_choice.backend, usage.choice.model, usage.choice.effort),
            runtime: usage.runtime
        }
      end

    state = %{state | usage: usage, turn_choice: turn_choice}
    if turn_choice, do: Chat.broadcast(state.slug, {:agent_running_choice, turn_choice})
    report_usage(state)
  end

  defp act({:plan, plan}, state),
    do: report_usage(%{state | usage: Usage.put_plan(state.usage, plan)})

  # A line after the stop comes from a port Clay no longer reads.
  defp act({:fail, message}, %{port: port} = state) when is_port(port) do
    if message == Backend.tools_missing() and not state.retried do
      retry_missing_tools(state)
    else
      stop_active(state, message)
    end
  end

  defp act({:fail, _message}, state), do: state
  defp act({:done, _error}, %{stopping: true} = state), do: %{state | done: true}

  defp act({:done, error}, state) do
    project = Projects.get!(state.slug)

    if Backend.stale_session?(error) and not state.retried do
      Usage.record(state.slug, state.usage_backend, state.usage)
      kill(state.port)
      project = Projects.get!(state.slug)

      Projects.update(project,
        agent_sessions: Map.delete(project.agent_sessions, state.usage_backend)
      )

      start_turn(%{state | retried: true}, state.turn)
    else
      Chat.append(project, :status, text: "Agent error: #{error}", level: "error")
      %{state | done: true}
    end
  end

  defp retry_missing_tools(state) do
    Usage.record(state.slug, state.usage_backend, state.usage)
    kill(state.port)
    project = Projects.get!(state.slug)

    Chat.append(project, :status,
      text: "Clay's tools didn't connect; retrying once.",
      level: "info"
    )

    Projects.update(project,
      agent_sessions: Map.delete(project.agent_sessions, state.usage_backend)
    )

    start_turn(%{state | retried: true}, state.turn)
  end

  # ---- turns ---------------------------------------------------------------

  defp maybe_start(%{port: nil, guard: nil, routing: nil, queue: [_ | _]} = state) do
    case pop_ready_queued(state.queue) do
      nil ->
        state

      {item, rest} ->
        if map_size(state.draining) > 0 do
          accelerate_draining(state)
        else
          project = Projects.get!(state.slug)

          case Clay.Proposals.Queue.admit(project) do
            true ->
              begin_message(state, item, rest)

            false ->
              Clay.Proposals.queued(project)
              state

            {:error, :expired} ->
              Chat.notify_transient(project,
                text:
                  "This proposal copy expired. Start another comparison in its original project.",
                level: "error"
              )

              %{state | queue: []} |> sync_queue()
          end
        end
    end
  end

  defp maybe_start(state), do: state

  defp pop_ready_queued(queue) do
    case Enum.split_while(queue, &(not &1.auto_start)) do
      {before_items, [first | after_items]} ->
        if first.carried_comment do
          {more_comments, tail} =
            Enum.split_while(after_items, &(&1.carried_comment and &1.auto_start))

          case tail do
            [next_msg | rest] when next_msg.auto_start ->
              {[first | more_comments] ++ [next_msg], before_items ++ rest}

            _ ->
              {[first | more_comments], before_items ++ tail}
          end
        else
          {[first], before_items ++ after_items}
        end

      _ ->
        nil
    end
  end

  defp begin_message(state, items, rest_queue) when is_list(items) do
    combined_prompt = Enum.map_join(items, "\n\n", & &1.prompt)
    {carried_items, state} = carry_comments_for_item(state, %{prompt: combined_prompt})
    batch = carried_items ++ items

    state =
      Map.put(
        state,
        :request_ids,
        Enum.flat_map(batch, fn
          %{id: id} when is_binary(id) -> [id]
          _ -> []
        end)
      )

    text = Enum.map_join(batch, "\n\n", & &1.prompt)
    images = Enum.flat_map(batch, & &1.images)
    project = Projects.get!(state.slug)

    baseline = unless hosted?(), do: History.snapshot(project)
    fit = unless hosted?(), do: fit_turn(state.fit_carry, project)
    seen_note = Seen.note(project)

    deadline =
      System.monotonic_time(:millisecond) +
        turn_timeout(state.slug)

    # A hosted turn's deadline is the Turn's to keep, capped by the session's lease.
    timer =
      unless hosted?(),
        do:
          Process.send_after(
            self(),
            {:turn_deadline, deadline},
            max(deadline - System.monotonic_time(:millisecond), 0)
          )

    state =
      %{
        state
        | queue: rest_queue,
          retried: false,
          stopping: false,
          request: text,
          deadline: deadline,
          timer: timer,
          clock: TurnClock.new(),
          before: baseline && baseline.hash,
          baseline: baseline,
          fit: fit,
          fit_carry: nil,
          started: DateTime.utc_now(),
          guard_job: nil,
          seen_note: seen_note,
          run_cost: Decimal.new(0)
      }
      |> sync_queue()

    try do
      start_turn(state, {text, images})
    rescue
      error ->
        if timer, do: Process.cancel_timer(timer)
        Registry.unregister(Clay.AgentRegistry, {:studio_turn, state.project.id})
        Registry.unregister(Clay.AgentRegistry, {:agent_calls, state.project.id})
        reraise error, __STACKTRACE__
    end
  end

  # A turn continued after an allowance pause settles a fit claim as the whole
  # change, from where the paused turn started.
  defp fit_turn({:carry, turn}, _project), do: turn

  defp fit_turn(nil, project) do
    case FitClaims.snapshot(project) do
      nil -> nil
      snapshot -> {snapshot, DateTime.utc_now()}
    end
  end

  defp start_turn(state, turn) do
    state =
      if state[:turn_id] do
        state
      else
        entry =
          Chat.append(Projects.get!(state.slug), :turn_start, requests: state[:request_ids] || [])

        Map.put(state, :turn_id, entry["id"])
      end

    unless hosted?() do
      key = {:studio_turn, state.project.id}
      Registry.unregister(Clay.AgentRegistry, key)
      {:ok, _} = Registry.register(Clay.AgentRegistry, key, state.turn_id)
      calls = {:agent_calls, state.project.id}
      Registry.unregister(Clay.AgentRegistry, calls)
      {:ok, _} = Registry.register(Clay.AgentRegistry, calls, state.turn_id)
    end

    if hosted?(), do: start_hosted(state, turn), else: start_local(state, turn)
  end

  # Hosted messages arrive without images: their attachments are staged uploads.
  defp start_hosted(state, {text, _images} = turn) do
    project = Projects.get!(state.slug)
    Chat.begin_turn(project)
    announce(state, :running)

    {:ok, pid} =
      Turn.start(project, text,
        deadline: state.deadline,
        fresh: is_nil(project.agent_sessions["codex"])
      )

    %{state | port: pid, turn_ref: Process.monitor(pid), turn: turn, stopping: false}
  end

  defp start_local(state, {text, images} = turn) do
    state = %{state | comment_key: Comments.key()}
    project = Projects.get!(state.slug)
    Drafts.save_main(project)
    Drafts.save_turn(project, state.started)
    Clay.Workpad.Drafts.sweep(project)
    Chat.begin_turn(project)
    Chat.export(project)
    backend = Backend.for(project.agent_backend)
    session = project.agent_sessions[backend_name(project)]

    handoff =
      Handoff.carry(project, backend_name(project), session,
        exclude_ids: state[:request_ids] || [],
        reason: if(state.retried, do: :stale_session)
      )

    prompt =
      notes(state, project, session, handoff, text) <>
        "\n\n" <> Comments.key_line(state.comment_key)

    Clay.Proposals.turn_started(project, state.started)
    announce(state, :running)

    case backend.command(project, prompt, session, images) do
      {:ok, command} ->
        state
        |> open_turn(project, backend, command, turn)
        |> commit_carried(project)
        |> commit_notes(project)

      {:error, error} ->
        fail_turn(state, project, Exception.message(error))
    end
  end

  # What changed while the agent's session wasn't looking: the folder it works
  # in (Clay.Agent.Namer.move_folder/1), the user's edits in the app
  # (Clay.Agent.Seen), and any conversation handoff across harness switches
  # (`Clay.Agent.Handoff`). Both fresh and returning sessions hear of an open
  # comparison (Clay.Proposals.Briefing), which no file shows.
  # The joined prompt drops any NUL, which would end the CLI's argument there.
  defp notes(_state, project, nil, handoff, text) do
    [project.agent_pick_note, Briefing.turn_line(project), handoff, text]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> String.replace(<<0>>, "")
  end

  defp notes(state, project, _session, handoff, text) do
    moved =
      if project.moved_from,
        do:
          "Clay renamed this project's folder: it is #{project.dir} now, no longer #{project.moved_from}."

    [moved, state.seen_note && state.seen_note.text, Briefing.turn_line(project), handoff, text]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> String.replace(<<0>>, "")
  end

  # The turn opened, so its notes are told, or weren't needed. A turn that
  # didn't open keeps both for the next try. Its CLI runs now, so nothing here
  # may raise: a folder line that didn't clear is only said again.
  defp commit_notes(state, project) do
    if project.moved_from || project.agent_pick_note, do: clear_moved(state.slug)
    Seen.commit(project, state.seen_note)
    %{state | seen_note: nil}
  end

  # Read again: update/2 saves every field, and the namer may have retitled
  # the project since the turn read it.
  defp clear_moved(slug) do
    Projects.update(Projects.get!(slug), moved_from: nil, agent_pick_note: nil)
  rescue
    error ->
      Logger.warning(
        "#{slug}: the folder line stays for the next turn: #{Exception.message(error)}"
      )
  end

  defp fail_turn(state, project, message) do
    Chat.append(project, :status, text: message, level: "error")
    comments = Enum.map(state.carrying, &%{&1 | state: :next}) ++ state.comments
    idle(%{state | comments: comments, carrying: []})
  end

  defp open_turn(state, project, backend, command, {text, _images} = turn) do
    left = max(state.deadline - System.monotonic_time(:millisecond), 1)
    Narrator.stop(state.narrator)
    Namer.name(project, backend, state.request || text)
    command = Launch.with_turn_token(command, project, state[:turn_id])
    # The process outlives the plain limit by the most Clay's own tools may add to it.
    port = Launch.open(command, project.dir, left + clay_wait_cap())
    settings = Launch.settings(command)

    usage =
      Usage.new(
        project,
        project.agent_sessions[backend_name(project)],
        Launch.passed(command)
      )

    turn_choice = %{
      backend: backend_name(project),
      model: usage.choice.model,
      effort: usage.choice.effort,
      label: Catalog.label(backend_name(project), usage.choice.model, usage.choice.effort),
      requested: usage.requested,
      passed: usage.passed,
      runtime: usage.runtime
    }

    Chat.broadcast(state.slug, {:agent_running_choice, turn_choice})

    check_quiet(
      codex_event(
        %{
          state
          | port: port,
            active_at: now(),
            open_tools: MapSet.new(),
            comments: Enum.map(state.comments, &%{&1 | handed: false}),
            note_tools: MapSet.new(),
            note_call: false,
            note_result: false,
            note_input: false,
            activity: Activity.new(),
            activity_sent: {nil, 0},
            narrator: Narrator.start(project, backend, state.request || text),
            backend: backend,
            usage: usage,
            usage_backend: backend_name(project),
            turn_choice: turn_choice,
            usage_sent: nil,
            partial: "",
            done: false,
            turn: turn,
            reply: nil,
            first_reply: nil,
            asked: false,
            plan_token: Clay.Agent.Codex.ChatGPTPlan.token(Launch.env(command)),
            sdk: if(settings, do: %{settings: settings, guard: Claude.guard(), released: false}),
            codex: Launch.codex(command),
            background: 0,
            replied: false
        },
        :start
      )
    )
  end

  defp codex_event(%{codex: nil} = state, _event), do: state

  defp codex_event(state, event) do
    {protocol, actions} = Clay.Agent.Codex.Turn.handle(state.codex, event)
    Enum.reduce(actions, %{state | codex: protocol}, &act/2)
  end

  # The advisory task finishes before the revision and the next queued message,
  # unless it outlasts `guard_hold/0`.
  defp finish(state, opts \\ []) do
    state = flush_draft(state)
    project = Projects.get!(state.slug)
    # Any mid-turn steers the runtime never consumed were declined; when not stopped they
    # queue for the next turn, and when stopped they wait paused for the person.
    state =
      state
      |> decline_steers(project,
        auto_start: not state.stopping,
        drop?: not is_nil(project.parent_id)
      )
      |> sync_queue()

    if state.port,
      do: Usage.record(state.slug, state.usage_backend, state.usage, turn_id: state[:turn_id])

    port_closed(state)
    # The agent is gone, so its tool calls still running must not write (`turn/1`).
    Registry.unregister(Clay.AgentRegistry, {:agent_calls, state.project.id})
    state = end_live(state)
    state = %{state | run_cost: Decimal.add(state.run_cost, usage_cost(state))}

    cond do
      state.port && opts[:guard] != false ->
        Chat.broadcast(state.slug, {:chat_delta, :reset})
        project = Projects.get!(state.slug)
        job = Guard.begin_job(project)
        hold = guard_hold()

        if hold == 0 do
          if job do
            Task.Supervisor.start_child(Clay.TaskSup, fn ->
              Guard.run(
                project,
                Application.get_env(:clay, :agent_guard_check, &Clay.Mechanics.check/1),
                job
              )
            end)
          end

          settle(%{state | port: nil, guard: nil, guard_job: nil})
        else
          task =
            Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
              if job,
                do:
                  Guard.run(
                    project,
                    Application.get_env(:clay, :agent_guard_check, &Clay.Mechanics.check/1),
                    job
                  ),
                else: :ok
            end)

          Process.send_after(self(), {:guard_hold, task.ref}, hold)
          %{state | port: nil, guard: task, guard_job: job}
        end

      state.port ->
        settle(%{state | port: nil})

      true ->
        idle(state)
    end
  end

  defp cancel_local_turn(state, opts) do
    announce_idle? = Keyword.get(opts, :announce_idle?, true)
    accelerate? = Keyword.get(opts, :accelerate?, false)
    project = Projects.get!(state.slug)
    had_turn? = is_port(state.port) or not is_nil(state.guard)
    studio_ctx = Clay.Workpad.studio_context(project)

    state = state |> flush_draft() |> clear_draft()
    state = state |> cancel_screening() |> cancel_routing()

    if state.guard do
      Task.shutdown(state.guard, :brutal_kill)
      Guard.interrupt(state.guard_job)
    end

    # Immediately invalidate the cancelled turn ID so late MCP/draft writes are rejected.
    Registry.unregister(Clay.AgentRegistry, {:studio_turn, project.id})
    Registry.unregister(Clay.AgentRegistry, {:agent_calls, project.id})

    # Start non-blocking async teardown for any open port.
    state =
      if is_port(state.port) do
        start_drain(state, accelerate?)
      else
        state
      end

    state =
      if project.parent_id do
        for item <- state.queue,
            is_map(item) and is_binary(item.id) and not Map.get(item, :carried_comment, false) do
          Chat.append(project, :message_state, message: item.id, state: "cancelled")
        end

        decline_steers(%{state | queue: []}, project, drop?: true)
      else
        state
        |> decline_steers(project, auto_start: false)
        |> pause_queue()
      end

    state = %{state | stopping: true, port: nil, guard: nil, guard_job: nil}

    Chat.append(project, :status, text: "Stopped.", level: "info")

    notice = if had_turn?, do: checkpoint(state), else: nil
    if had_turn?, do: uncopied_drafts_notice(project, state)

    state = end_live(state)
    Projects.refresh_card(project)

    Clay.Workpad.studio_cast(
      studio_ctx,
      :turn_stopped,
      [],
      %{}
    )

    Chat.end_turn(project)

    if state[:turn_id] do
      Chat.append(project, :turn_end,
        turn_id: state.turn_id,
        backend: state.usage_backend,
        session: state.usage_backend && project.agent_sessions[state.usage_backend]
      )
    end

    Chat.broadcast(state.slug, {:agent_running_choice, nil})
    Clay.Proposals.turn_finished(project, state.started, true)
    if state.request, do: Namer.name(project, Backend.for(project.agent_backend), state.request)
    if project.move_folder, do: Process.send_after(self(), :follow_title, Namer.folder_delay())
    Chat.broadcast(state.slug, {:chat_delta, :reset})
    if notice, do: Chat.append(project, :fit_claim, notice)
    if state.timer, do: Process.cancel_timer(state.timer)

    state = if hosted?(), do: state, else: park_comments(state)

    state = %{
      state
      | turn_id: nil,
        turn_choice: nil,
        deadline: nil,
        timer: nil,
        partial: "",
        baseline: nil,
        stopping: false,
        sdk: nil,
        codex: nil,
        background: 0,
        replied: false
    }

    if announce_idle? do
      announce(state, if(state.screening, do: :running, else: :idle))
    end

    sync_queue(state)
  end

  defp start_drain(state, accelerate?) do
    port = state.port

    drain = %{
      port: port,
      backend: state.backend,
      usage: state.usage,
      usage_backend: state.usage_backend,
      codex: state.codex,
      sdk: state.sdk,
      turn_id: state[:turn_id],
      partial: "",
      timers: [],
      escalated: false
    }

    grace =
      if accelerate?,
        do: min(interrupt_grace(), 500),
        else: interrupt_grace()

    drain =
      cond do
        # Antigravity and Grok trap SIGTERM to clean up descendants (priv/agent/acp_turn.exs:42,578-583).
        state.backend in [Clay.Agent.Antigravity, Clay.Agent.Grok] ->
          Clay.Process.terminate(port)
          timer = Process.send_after(self(), {:drain_kill, port}, teardown_kill_grace())
          %{drain | timers: [timer], escalated: true}

        is_map(state.sdk) and not state.sdk.released ->
          Clay.Process.terminate(port)
          timer = Process.send_after(self(), {:drain_kill, port}, teardown_kill_grace())
          %{drain | timers: [timer], escalated: true}

        is_map(state.codex) ->
          {codex, actions} = Clay.Agent.Codex.Turn.handle(state.codex, :interrupt)
          drain = apply_drain_actions(%{drain | codex: codex}, actions)
          timer = Process.send_after(self(), {:drain_escalate, port}, grace)
          %{drain | timers: [timer | drain.timers]}

        is_map(state.sdk) ->
          if Launch.send_line(port, %{clay: "interrupt"}) == :ok do
            timer = Process.send_after(self(), {:drain_escalate, port}, grace)
            %{drain | timers: [timer]}
          else
            Clay.Process.terminate(port)
            timer = Process.send_after(self(), {:drain_kill, port}, teardown_kill_grace())
            %{drain | timers: [timer], escalated: true}
          end

        true ->
          Clay.Process.interrupt(port)
          timer = Process.send_after(self(), {:drain_kill, port}, teardown_kill_grace())
          %{drain | timers: [timer], escalated: true}
      end

    %{state | draining: Map.put(state.draining, port, drain)}
  end

  defp accelerate_draining(state) do
    draining =
      Map.new(state.draining, fn {port, drain} ->
        if drain.escalated do
          {port, drain}
        else
          cancel_drain_timers(drain)

          if is_map(drain.sdk),
            do: Clay.Process.interrupt(port),
            else: Clay.Process.terminate(port)

          timer = Process.send_after(self(), {:drain_kill, port}, teardown_kill_grace())
          {port, %{drain | timers: [timer], escalated: true}}
        end
      end)

    %{state | draining: draining}
  end

  defp drain_line(state, port, line) do
    drain = Map.fetch!(state.draining, port)

    if drain.codex do
      case Jason.decode(line) do
        {:ok, %{} = frame} ->
          drain_codex_event(state, port, frame)

        _ ->
          actions = Backend.decode_line(drain.backend, line)
          drain = apply_drain_actions(drain, actions)
          %{state | draining: Map.put(state.draining, port, drain)}
      end
    else
      actions = Backend.decode_line(drain.backend, line)
      drain = apply_drain_actions(drain, actions)
      %{state | draining: Map.put(state.draining, port, drain)}
    end
  end

  defp drain_codex_event(state, port, event) do
    case Map.get(state.draining, port) do
      %{codex: %{} = codex} = drain ->
        {protocol, actions} = Clay.Agent.Codex.Turn.handle(codex, event)
        drain = apply_drain_actions(%{drain | codex: protocol}, actions)
        %{state | draining: Map.put(state.draining, port, drain)}

      _ ->
        state
    end
  end

  defp apply_drain_actions(drain, actions) do
    Enum.reduce(actions, drain, fn
      {:permission, request}, d when is_map(d.sdk) ->
        Launch.send_line(d.port, %{
          clay: "permission",
          id: request["id"],
          behavior: "deny",
          message: "The turn was stopped."
        })

        d

      {:usage, {:result, _} = scope, counts}, %{backend: Clay.Agent.Claude} = d ->
        %{d | usage: Usage.put_stopped_turn(d.usage, scope, counts)}

      {:usage, scope, counts}, d ->
        %{d | usage: Usage.put(d.usage, scope, counts)}

      {:runtime, info}, d ->
        %{d | usage: Usage.put_runtime(d.usage, info)}

      {:plan, plan}, d ->
        %{d | usage: Usage.put_plan(d.usage, plan)}

      {:write, frame}, d ->
        Launch.send_line(d.port, frame)
        d

      :close_input, d ->
        Clay.Process.close_input(d.port)
        d

      :terminate, d ->
        Clay.Process.terminate(d.port)
        d

      {:timer, event, ms}, d ->
        timer = Process.send_after(self(), {:codex_event, d.port, event}, ms)
        %{d | timers: [timer | d.timers]}

      _, d ->
        d
    end)
  end

  defp finish_drain(state, port) do
    case Map.pop(state.draining, port) do
      {nil, _} ->
        state

      {drain, draining} ->
        cancel_drain_timers(drain)
        Clay.Process.close(port)

        if drain.usage_backend do
          Usage.record(state.slug, drain.usage_backend, drain.usage, turn_id: drain.turn_id)
        end

        if is_nil(state.port) do
          Seen.port_closed(Projects.get!(state.slug))
        end

        %{state | draining: draining} |> maybe_start()
    end
  end

  defp cancel_drain_timers(drain) do
    for timer <- drain.timers, do: Process.cancel_timer(timer)
  end

  defp uncopied_drafts_notice(project, state) do
    unless Clay.Hosted.enabled?() or is_nil(state.started) do
      case Drafts.uncopied(project, state.started) do
        [] ->
          :ok

        drafts ->
          pending =
            Enum.map(drafts, fn meta ->
              names =
                case Drafts.read_scene(Drafts.project(project, meta)) do
                  {:ok, scene} -> Map.new(scene.objects, &{&1.id, &1.name})
                  _ -> %{}
                end

              parts = Enum.map(meta["objects"], &(names[&1] || ClayWeb.Chat.Turn.humanize(&1)))
              meta |> Map.take(~w(id name objects)) |> Map.put("parts", parts)
            end)

          names =
            Enum.map_join(pending, "; ", &"#{Enum.join(&1["parts"], ", ")} in #{&1["name"]}")

          Chat.append(project, :status,
            text: "Not in your design yet: #{names}. They're in drafts you can look at.",
            level: "info",
            pending_drafts: pending,
            turn_id: state[:turn_id]
          )
      end
    end
  end

  defp settle(state) do
    project = Projects.get!(state.slug)
    notice = checkpoint(state)
    uncopied_drafts_notice(project, state)
    idle(state, notice)
  end

  # A fit claim's notice follows the turn's revision card, which the page
  # shows when the agent goes idle.
  defp idle(state, fit_notice \\ nil) do
    state = state |> flush_draft() |> clear_draft()
    state = end_live(state)
    project = Projects.get!(state.slug)
    # The turn may have edited files no render saw; its card reads them now.
    Projects.refresh_card(project)

    Clay.Workpad.studio_cast(
      Clay.Workpad.studio_context(project),
      if(state.stopping, do: :turn_stopped, else: :turn_completed),
      [],
      %{}
    )

    Registry.unregister(Clay.AgentRegistry, {:studio_turn, project.id})
    Registry.unregister(Clay.AgentRegistry, {:agent_calls, project.id})
    Chat.end_turn(project)

    if state[:turn_id] do
      Chat.append(project, :turn_end,
        turn_id: state.turn_id,
        backend: state.usage_backend,
        session: state.usage_backend && project.agent_sessions[state.usage_backend]
      )
    end

    state = %{state | turn_id: nil, turn_choice: nil}
    Chat.broadcast(state.slug, {:agent_running_choice, nil})
    Clay.Proposals.turn_finished(project, state.started, state.stopping)
    if state.request, do: Namer.name(project, Backend.for(project.agent_backend), state.request)
    if project.move_folder, do: Process.send_after(self(), :follow_title, Namer.folder_delay())
    Chat.broadcast(state.slug, {:chat_delta, :reset})
    announce(state, if(state.screening, do: :running, else: :idle))
    if fit_notice, do: Chat.append(project, :fit_claim, fit_notice)
    if state.timer, do: Process.cancel_timer(state.timer)

    state =
      cond do
        hosted?() -> state
        state.stopping -> park_comments(state)
        true -> state |> carry_comments(:waiting) |> park_pins()
      end

    maybe_start(%{
      state
      | port: nil,
        guard_job: nil,
        deadline: nil,
        timer: nil,
        partial: "",
        baseline: nil,
        stopping: false,
        sdk: nil,
        codex: nil,
        background: 0,
        replied: false
    })
  end

  # A revision of what the turn changed (docs/HISTORY.md). Nothing changed
  # since the turn started, nothing saved: after a restore the latest revision
  # holds the state the restore replaced, so comparing with it isn't enough.
  # Returns the chat notice of the fit claim the revision settled, if any.
  defp checkpoint(state) do
    with {:ok, project} <- Projects.get(state.slug),
         true <- not is_nil(state.before) and History.fingerprint(project) != state.before do
      case History.checkpoint_turn(project, state.baseline, History.first_sentence(label(state))) do
        {:error, msg} ->
          Logger.warning("#{state.slug}: no revision after the agent's turn: #{msg}")
          nil

        {:ok, revision} ->
          settle_fit_claim(project, state, revision["n"])

        :unchanged ->
          nil
      end
    else
      _ -> nil
    end
  end

  # A fit claim must never cost the user their conversation.
  defp settle_fit_claim(_project, %{fit: nil}, _n), do: nil

  defp settle_fit_claim(project, %{fit: {snapshot, started}} = state, n) do
    case FitClaims.settle_turn(project, snapshot, started, n) do
      :none -> nil
      {:ok, claim} -> FitClaims.chat_entry(project, claim)
      {:error, claim, message} -> FitClaims.chat_entry(project, claim, message)
    end
  rescue
    error ->
      Logger.warning("#{state.slug}: fit claim not settled: #{Exception.message(error)}")
      nil
  end

  # A turn that ends in a question closes with a reply explaining it, so the
  # change is in its first reply.
  defp label(%{asked: true, first_reply: first}) when is_binary(first), do: first
  defp label(state), do: state.reply

  # A local turn's CLI is gone: what it changed is the agent's (Clay.Agent.Seen).
  defp port_closed(%{port: port} = state) when is_port(port) do
    project = Projects.get!(state.slug)
    Seen.port_closed(project)

    unless Clay.Hosted.enabled?() or Clay.Hosted.owner_mode?() do
      with {:ok, bytes} <- File.read(Clay.Project.path(project, "drafts/main.json")),
           {:ok, before} when is_map(before) <- Jason.decode(bytes),
           after_hashes = Drafts.main_hashes(project),
           files =
             Enum.filter(
               Enum.uniq(Map.keys(before) ++ Map.keys(after_hashes)),
               &(before[&1] != after_hashes[&1])
             ),
           true <- files != [] do
        names = files |> Enum.sort() |> Enum.join(", ")

        Logger.warning(%{
          event: :main_moved_outside_copy,
          project_id: project.id,
          count: length(files)
        })

        undo = " If that wasn't you, Undo on the card below takes it back."

        Chat.append(project, :status,
          text: "Your design's files changed outside a draft during this turn: #{names}." <> undo,
          level: "info"
        )
      end
    end
  end

  defp port_closed(_state), do: :ok

  defp kill(port) when is_port(port), do: Clay.Process.stop(port)
  defp kill(pid) when is_pid(pid), do: Turn.cancel(pid)

  defp drop_turn(%{turn_ref: ref} = state) do
    if ref, do: Process.demonitor(ref, [:flush])
    %{state | port: nil, turn_ref: nil, stopping: false}
  end

  defp hosted?, do: Clay.Hosted.enabled?() and Clay.Hosted.role() == :control

  # `resume: true` offers Continue under the message: the next turn picks up
  # the same conversation.
  defp stop_active(state, message, opts \\ []) do
    if state.port, do: kill(state.port)
    port_closed(state)

    if state.guard do
      Task.shutdown(state.guard, :brutal_kill)
      Guard.interrupt(state.guard_job)
    end

    resume = if opts[:resume], do: [resume: true], else: []
    Chat.append(Projects.get!(state.slug), :status, [text: message, level: "error"] ++ resume)

    settle(%{state | port: nil, guard: nil})
  end

  # The most a turn can run however busy the agent is: a backstop, since a
  # stuck agent stops sooner on `quiet_limit/1`. Time the turn waits inside
  # Clay's own tools is added on top, up to `clay_wait_cap/0`.
  defp turn_timeout(slug) do
    if Clay.Allowance.for_tenant(Projects.get!(slug).tenant_id).managed?,
      do:
        min(
          Application.get_env(:clay, :agent_turn_timeout, to_timeout(minute: 30)),
          to_timeout(minute: 30)
        ),
      else: Application.get_env(:clay, :agent_turn_timeout, to_timeout(hour: 1))
  end

  # The most time inside Clay's own tools that a turn's limit leaves out.
  defp clay_wait_cap,
    do: Application.get_env(:clay, :agent_clay_wait_cap, to_timeout(minute: 20))

  # The longest the turn-end assembly check keeps the turn open. In owner mode
  # it runs async (0 ms hold) so turns finish immediately.
  defp guard_hold do
    default = if Clay.Hosted.owner_mode?(), do: 0, else: to_timeout(second: 5)
    Application.get_env(:clay, :agent_guard_hold, default)
  end

  defp due?(%{deadline: nil}), do: false

  defp due?(state),
    do: TurnClock.due?(state.clock, state.deadline, now(), clay_wait_cap())

  # How long the CLI may print nothing before the turn stops. Claude Code
  # prints while the model thinks; a tool call gets as long as Clay's MCP
  # tools may take (`MCP_TOOL_TIMEOUT` in `Clay.Agent.Claude`). After the
  # model's reply, the CLI only has its result to print and exit.
  defp quiet_limit(%{open_tools: open} = state) do
    cond do
      MapSet.size(open) > 0 ->
        Application.get_env(:clay, :agent_tool_timeout, to_timeout(minute: 16))

      state.replied ->
        Application.get_env(:clay, :agent_reply_grace, to_timeout(second: 10))

      true ->
        Application.get_env(:clay, :agent_quiet_timeout, to_timeout(minute: 5))
    end
  end

  defp check_quiet(state) do
    every = min(to_timeout(second: 5), max(div(quiet_limit(state), 4), 10))
    Process.send_after(self(), {:quiet_check, state.port}, every)
    state
  end

  defp interrupt_grace,
    do: Application.get_env(:clay, :agent_interrupt_grace, to_timeout(second: 2))

  defp teardown_kill_grace,
    do: Application.get_env(:clay, :agent_teardown_kill_grace, 2_500)

  # Claude Code can sit after a turn that ran a subagent with neither its
  # result nor its exit. The reply is in its transcript, so the turn is done.
  defp replied_stop(state) do
    Logger.info("#{state.slug}: the agent replied, then its CLI went quiet; ending the turn")
    kill(state.port)
    finish(%{state | done: true})
  end

  defp quiet_stop(state, limit) do
    stop_active(
      state,
      "The agent stopped responding for #{span(limit)}, so Clay ended the turn.",
      resume: true
    )
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The running turn's line hears of a new phase at once, and of counts
  # (thinking tokens, lines written) at most once a second.
  defp live(%{activity: nil} = state, _action), do: state

  defp live(state, action) do
    activity = Activity.apply(state.activity, action)
    view = activity_view(activity, state)
    {sent, sent_at} = state.activity_sent

    if Activity.changed?(sent, view) or (view != sent and now() - sent_at >= 1000) do
      announce_activity(state, view)
      Clay.Proposals.progress(state.project, :activity, view)
      Clay.Workpad.studio_cast(Clay.Workpad.studio_context(state.project), :phase, [], view)
      %{state | activity: activity, activity_sent: {view, now()}}
    else
      %{state | activity: activity}
    end
  end

  defp activity_view(activity, state) do
    activity
    |> Activity.view()
    |> Map.put("turn", state.started && DateTime.to_iso8601(state.started))
    |> Map.put("turn_id", state[:turn_id])
  end

  # The turn's process ended: no more narration or live status.
  defp end_live(%{activity: nil, narrator: nil} = state), do: state

  defp end_live(state) do
    Narrator.stop(state.narrator)

    if state.activity do
      announce_activity(state, nil)
      Clay.Proposals.progress(state.project, :activity, nil)
    end

    %{state | activity: nil, activity_sent: {nil, 0}, narrator: nil}
  end

  defp span(ms) when ms < 60_000, do: "#{max(div(ms, 1000), 1)} s"
  defp span(ms) when ms < 3_600_000, do: "#{div(ms, 60_000)} min"
  defp span(ms), do: "#{div(ms, 3_600_000)} h"

  defp report_usage(state) do
    if not hosted?() do
      sent =
        Clay.Proposals.emit_usage(
          state.project,
          Usage.summary(state.usage, state.usage_backend),
          state.usage_sent,
          now()
        )

      %{state | usage_sent: sent}
    else
      state
    end
  end

  defp usage_cost(state) do
    case Usage.summary(state.usage, state.usage_backend) do
      %{"estimated_cost_usd" => cost} when is_number(cost) -> Decimal.from_float(cost * 1.0)
      _ -> Decimal.new(0)
    end
  end

  defp allowance_ceiling?(state) do
    Clay.Allowance.for_tenant(Projects.get!(state.slug).tenant_id).managed? &&
      Decimal.compare(
        Decimal.add(state.run_cost, usage_cost(state)),
        Clay.Billing.Catalog.cost(Clay.Billing.Catalog.units()["session_ceiling"])
      ) != :lt
  end

  defp deadline_stop(state) do
    if Clay.Allowance.for_tenant(Projects.get!(state.slug).tenant_id).managed?,
      do: pause_allowance(state, "wall_time"),
      else:
        stop_active(
          state,
          "The agent turn ran out of time after #{span(turn_timeout(state.slug))}.",
          resume: true
        )
  end

  defp pause_allowance(state, reason) do
    if is_port(state.port) do
      kill(state.port)
      Usage.record(state.slug, state.usage_backend, state.usage)
      port_closed(state)
    end

    if state.guard do
      Task.shutdown(state.guard, :brutal_kill)
      Guard.interrupt(state.guard_job)
    end

    state = state |> cancel_screening() |> cancel_routing()
    project = Projects.get!(state.slug)

    revision =
      case allowance_checkpoint(project, state.baseline) do
        {:ok, %{"n" => n}} -> n
        _ -> nil
      end

    {prompt, images} = state.turn || {"Continue the previous change.", []}

    Projects.update(project,
      allowance_pause: %{
        "reason" => reason,
        "hosted" => hosted?(),
        "revision" => revision,
        "prompt" => prompt,
        "images" => images,
        "fit" => FitClaims.dump_turn(state.fit)
      }
    )

    state = if hosted?(), do: state, else: park_comments(state)
    idle(%{state | port: nil, guard: nil, queue: []})
  end

  defp existing_pin(project, id) do
    project
    |> Chat.pad_comment_history()
    |> Comments.fold()
    |> Enum.find(&(get_in(&1, ["pin", "client_id"]) == id))
  end

  defp comment_ref, do: :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)

  defp without_key(text, key) when is_binary(text) and is_binary(key) and key != "" do
    if String.contains?(text, key),
      do: without_key(String.replace(text, key, ""), key),
      else: text
  end

  defp without_key(text, _key), do: text

  defp comment_picture(project, %{"pictures" => [path | _]}) when is_binary(path) do
    case Projects.safe_path(project, path) do
      {:ok, file} -> if File.regular?(file), do: path
      _ -> nil
    end
  end

  defp comment_picture(_project, _item), do: nil

  defp comment_message(project, comment) do
    comment = Comments.mark_stale(project, comment)

    {text, images} =
      if Map.get(comment, :pin),
        do: Comments.pin_message(comment),
        else: Comments.message(comment)

    images =
      Enum.filter(images, fn path ->
        case Projects.safe_path(project, path) do
          {:ok, file} -> File.regular?(file)
          _ -> false
        end
      end)

    {text, images}
  end

  defp recover_comments(project) do
    project
    |> Chat.pad_comment_history()
    |> Comments.fold()
    |> Enum.flat_map(fn row ->
      if row["state"] in ["waiting", "next"] do
        case Comments.clean(row["text"]) do
          {:ok, text} ->
            if row["state"] == "waiting",
              do: Chat.append(project, :pad_comment_state, comment: row["id"], state: "next")

            [
              %{
                pin: row["pin"],
                id: row["id"],
                text: text,
                label: row["label"],
                path: row["path"],
                area_id: row["area_id"],
                area_name: row["area_name"],
                state: :next,
                handed: false,
                ref: comment_ref()
              }
            ]

          _ ->
            []
        end
      else
        []
      end
    end)
  end

  defp confirm_comments(%{comments: []} = state, _text), do: state

  defp confirm_comments(state, text) do
    refs = Comments.refs(text)

    {received, remaining} =
      Enum.split_with(state.comments, fn comment ->
        comment.handed and {state.comment_key, comment.ref} in refs
      end)

    project = Projects.get!(state.slug)

    for comment <- received,
        do: Chat.append(project, :pad_comment_state, comment: comment.id, state: "received")

    %{state | comments: remaining}
  end

  defp carry_comments_for_item(state, item) do
    project = Projects.get!(state.slug)

    {carry, remaining} =
      Enum.split_with(state.comments, fn comment ->
        if Map.get(comment, :pin) do
          {text, _} = comment_message(project, comment)
          String.contains?(item.prompt, text)
        else
          true
        end
      end)

    {messages, state} =
      Enum.map_reduce(Enum.reject(carry, &Map.get(&1, :pin)), state, fn comment, acc ->
        {text, images} = comment_message(project, comment)
        entry = Chat.append(project, :user, text: text, images: images, queued: true)

        next_queue_item(acc, entry["id"], text, text, images, nil,
          state: :queued,
          auto_start: true,
          carried_comment: true
        )
      end)

    {messages, %{state | comments: remaining, carrying: state.carrying ++ carry}}
  end

  defp carry_comments(state, which) do
    project = Projects.get!(state.slug)

    {carry, remaining} =
      Enum.split_with(state.comments, fn comment ->
        if Map.get(comment, :pin) do
          {text, _} = comment_message(project, comment)

          which == :all and
            Enum.any?(state.queue, &String.contains?(&1.prompt, text))
        else
          which == :all or comment.state == :waiting
        end
      end)

    {messages, state} =
      Enum.map_reduce(Enum.reject(carry, &Map.get(&1, :pin)), state, fn comment, acc ->
        {text, images} = comment_message(project, comment)
        entry = Chat.append(project, :user, text: text, images: images, queued: true)

        next_queue_item(acc, entry["id"], text, text, images, nil,
          state: :queued,
          auto_start: true,
          carried_comment: true
        )
      end)

    %{
      state
      | comments: remaining,
        carrying: state.carrying ++ carry,
        queue: messages ++ state.queue
    }
  end

  defp commit_carried(state, project) do
    for comment <- state.carrying do
      try do
        Chat.append(project, :pad_comment_state, comment: comment.id, state: "carried")
      rescue
        error ->
          Logger.warning(
            "#{state.slug}: the comment stays recoverable: #{Exception.message(error)}"
          )
      end
    end

    %{state | carrying: []}
  end

  defp drop_comments(state) do
    project = Projects.get!(state.slug)

    for comment <- state.comments,
        do: Chat.append(project, :pad_comment_state, comment: comment.id, state: "dropped")

    %{state | comments: []}
  end

  defp park_pins(state) do
    project = Projects.get!(state.slug)

    comments =
      Enum.map(state.comments, fn comment ->
        if not is_nil(Map.get(comment, :pin)) and comment.state == :waiting do
          Chat.append(project, :pad_comment_state, comment: comment.id, state: "next")
          %{comment | state: :next, handed: false}
        else
          comment
        end
      end)

    %{state | comments: comments}
  end

  defp park_comments(state) do
    project = Projects.get!(state.slug)

    comments =
      Enum.map(state.comments, fn comment ->
        if comment.state != :next,
          do: Chat.append(project, :pad_comment_state, comment: comment.id, state: "next")

        %{comment | state: :next, handed: false}
      end)

    %{state | comments: comments}
  end

  defp draft_timer(delay) do
    token = make_ref()
    {Process.send_after(self(), {:flush_draft, token}, delay), token}
  end

  defp flush_draft(%{draft_timer: nil} = state), do: state

  defp flush_draft(state) do
    {timer, _} = state.draft_timer
    Process.cancel_timer(timer)
    Chat.persist_draft(state.project, state.draft_text)
    %{state | draft_timer: nil}
  end

  defp clear_draft(state) do
    if state.draft_timer do
      {timer, _} = state.draft_timer
      Process.cancel_timer(timer)
    end

    %{state | draft_text: "", draft_timer: nil}
  end

  @impl GenServer
  def terminate(_reason, state) do
    # Whatever runs is going away: a page that opens now reads idle.
    Registry.update_value(Clay.AgentRegistry, state.slug, fn _ -> @at_rest end)

    try do
      flush_draft(state)
      Clay.Workpad.studio_cast(Clay.Workpad.studio_context(state.project), :turn_failed, [], %{})
      Chat.end_turn(state.project)
      if state[:turn_id], do: Chat.append(state.project, :turn_end, turn_id: state.turn_id)

      if state.port || state.draft_text != "" do
        Chat.broadcast(state.slug, {:chat_delta, :reset})
        announce(state, :idle)
      end
    after
      state |> cancel_screening() |> cancel_routing()
      Narrator.stop(state.narrator)
      if state.port, do: kill(state.port)
      port_closed(state)

      for {port, drain} <- state.draining do
        cancel_drain_timers(drain)
        Clay.Process.terminate(port)
        Clay.Process.close(port)
      end

      if state.guard do
        Task.shutdown(state.guard, :brutal_kill)
        Guard.interrupt(state.guard_job)
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # Hosted turns always run Codex on the worker; `"codex"` marks a thread there.
  defp backend_name(project), do: if(hosted?(), do: "codex", else: project.agent_backend)

  defp forget_session(slug) do
    project = Projects.get!(slug)

    Projects.update(project,
      agent_sessions: Map.delete(project.agent_sessions, backend_name(project)),
      agent_pick_note: nil
    )

    # The menu's toast says it in the same words. Hosted, the user talks to
    # Clay, whatever runs the turn.
    text =
      if hosted?(),
        do: "Started a new conversation.",
        else: "Started a new #{project.agent_backend} conversation."

    Chat.append(project, :conversation_reset, backend: backend_name(project))
    Chat.append(project, :status, text: text, level: "info")

    :ok
  end
end
