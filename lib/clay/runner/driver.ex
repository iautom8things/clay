defmodule Clay.Runner.Driver do
  @moduledoc """
  Runs one hosted session on the worker. The worker application starts it when `CLAY_GATEWAY_URL` is set.

  It writes `CLAY_GATEWAY_CA_PEM` to `<work>/runner/gateway-ca.pem`, exchanges
  the bootstrap token once at `<gateway>/runner/bootstrap` and starts the
  runner client with that CA and itself as owner. The token is single-use, so
  the driver never starts twice: the application marks it significant, and
  any exit of the driver ends the BEAM and the task.

  Commands run in order and are acknowledged strictly in sequence order. A
  sequence it has already received is ignored, since a restarted client
  replays from the last acknowledgement. `restore` and `turn` run one at a
  time; `stop`, `stage`, `checkpoint` and `fit_photo` act as soon as they
  arrive, `stage` and `checkpoint` as answers to the running turn, and their
  acknowledgements wait for the turn's.

    * `restore` puts the project at the fixed path `<work>/project`, which
      Codex resume needs: `source` written to `main` at version 0, or the
      signed GET of the checkpoint archive unpacked. `settings`, the
      tenant's printer and fits, go to `<work>/runner/settings.json`,
      outside the checkpoint, and `:settings_file` points there for the
      session (`Clay.Settings`). A restore that fails
      emits `stopped {reason: "restore_failed"}` and the driver exits, so no
      turn runs and no checkpoint is made from that tree.
    * `turn` runs Codex (`Clay.Agent.Codex.command/4`), with `SSL_CERT_FILE`
      naming the gateway CA and Clay's tools on the loopback
      (`Clay.MCP.Loopback`, started and linked after bootstrap), which takes
      calls only while Codex runs. Agent text becomes `chat`,
      a tool call `progress {text}`, and a bare `progress {}` goes out every
      four minutes until the turn completes, so the idle stop never fires
      mid-turn. The thread ID is kept in `.clay/codex/clay-thread`, inside the
      checkpoint; `fresh` starts a new thread, and a stale one is retried once
      without it, with the user's message. A thread Codex finds full, as the
      gateway tells it near its limits
      (`Clay.Agent.Codex.Hosted.context_full?/1`), is resumed mid-turn, so
      Codex compacts it first, while its rollout is small enough to keep
      (`Clay.Agent.Codex.Hosted.compactable?/2`). One past that, or one the
      gateway refuses as too large
      (`Clay.Agent.Codex.Hosted.thread_too_large?/1`), is replaced by a
      fresh one whose prompt is the conversation's recap
      (`Clay.Runner.Recap`, kept in the checkpoint), unless it began in this
      run and nothing happened in it. A turn does either at most twice in
      all. A thread left behind, there or by `fresh`, is forgotten
      (`Clay.Agent.Codex.Hosted.forget_thread/2`). An agent error reaches
      the chat once, when Codex exits.
      `stop` kills Codex and the turn ends as usual; a turn still queued is
      dropped, acknowledged without running. A killed Codex can leave a model
      request the gateway holds, one per session, until the provider ends it,
      so while the drain runs the gateway is asked to cut it
      (`DELETE /v1/responses`); any answer but 204 is logged.
    * When Codex exits the loopback is drained: it refuses new calls, a
      running call is killed at once after `stop`, an output limit or the
      turn deadline and gets 30 seconds otherwise, background thumbnails get
      five, and every command they started has exited. Then the project is
      settled (`Clay.Runner.Settle`: a render, a History revision and the card,
      within `:settle_timeout`), packed to
      `<work>/runner/checkpoint.tar.zst`, and `checkpoint {sha256, size}` is
      emitted. A `stage` answer is POSTed and `artifact` emitted with the
      staged key; then control's `checkpoint` answer ends the turn:
      `turn_completed`, then the held acknowledgements. An answer counts only
      where it can be one, `{reason}` once the checkpoint event is out and
      `{version}` once the artifact is, so a late answer to an earlier turn
      can't end this one. A failed POST, or five minutes without the next
      answer, ends it without a promotion.
    * `fit_photo` is checked in a task as soon as it arrives, even mid-turn,
      since its signed GET expires (`Clay.Runner.FitPhoto`), one photo at a
      time: downloaded to `<work>/uploads`, outside the project, mat-checked
      and deleted, and answered with `fit_claim` or `fit_claim_refused`. It
      is acknowledged as it arrives, and a bare `progress {}` goes out every
      four minutes while a check runs, as during a turn.

  Options: `:gateway_url` and `:ca_pem` (from config), `:work` (`/work`),
  `:heartbeat`, `:answer_timeout`, `:turn_timeout`, `:settle_timeout` (60
  seconds) and `:max_restore` (the checkpoint byte limit),
  `:bootstrap_attempts` (six, five seconds apart: the task can start before
  control opens its session), `:drain_grace` and `:settle` (the drain's
  waits), `:loopback` (options for `Clay.MCP.Loopback`), and `:bootstrap`
  and `:start_client` functions in place of `Clay.Runner.Bootstrap.exchange/2`
  and `Clay.Runner.start_client/1`.
  """

  use GenServer, restart: :temporary
  require Logger

  alias Clay.{History, Project, Projects}
  alias Clay.Agent.{Backend, Codex}
  alias Clay.Agent.Codex.Hosted
  alias Clay.MCP.Loopback
  alias Clay.Runner.{Client, Download, FitPhoto, Recap, Settle}
  alias Clay.Storage.{Archive, Checkpoints}

  @client Clay.Runner.Driver.Client
  @max_text 65_525
  @drain to_timeout(second: 30)
  @restarts 2
  @outgrown "Clay stopped this turn: the conversation grew too large for Clay's model " <>
              "gateway again after making room for it twice. Send a message to carry on, " <>
              "or ask for a smaller step."
  @carry_on "Clay summarized this conversation to fit Clay's model gateway. Carry on from " <>
              "the user's last message."

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(opts) do
    work = Keyword.get(opts, :work, "/work")

    state = %{
      gateway_url: Keyword.fetch!(opts, :gateway_url),
      ca_pem: Keyword.get(opts, :ca_pem),
      bootstrap: Keyword.get(opts, :bootstrap, &Clay.Runner.Bootstrap.exchange/2),
      bootstrap_attempts: Keyword.get(opts, :bootstrap_attempts, 6),
      start_client: Keyword.get(opts, :start_client, &Clay.Runner.start_client/1),
      heartbeat: Keyword.get(opts, :heartbeat, to_timeout(minute: 4)),
      answer_timeout: Keyword.get(opts, :answer_timeout, to_timeout(minute: 5)),
      turn_timeout: Keyword.get(opts, :turn_timeout, to_timeout(minute: 60)),
      settle_timeout: Keyword.get(opts, :settle_timeout, to_timeout(minute: 1)),
      settle_fun: Keyword.get(opts, :settle_fun, &Settle.run/3),
      max_restore: Keyword.get(opts, :max_restore, Checkpoints.max_bytes()),
      drain_grace: Keyword.get(opts, :drain_grace, to_timeout(second: 30)),
      settle: Keyword.get(opts, :settle, to_timeout(second: 5)),
      loopback_opts: Keyword.get(opts, :loopback, []),
      loopback: nil,
      paths: %{
        ca: Path.join(work, "runner/gateway-ca.pem"),
        outbox: Path.join(work, "runner/outbox.json"),
        checkpoint: Path.join(work, "runner/checkpoint.tar.zst"),
        restore: Path.join(work, "runner/restore.tar.zst"),
        settings: Path.join(work, "runner/settings.json"),
        project: Path.join(work, "project"),
        uploads: Path.join(work, "uploads")
      },
      ca: nil,
      received: 0,
      acked: 0,
      done: MapSet.new(),
      queue: [],
      project: nil,
      recap: [],
      job: nil,
      photo: nil,
      photos: :queue.new(),
      photo_heartbeat: nil,
      event_ack: 0,
      exiting: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    File.mkdir_p!(Path.dirname(state.paths.ca))
    state = write_ca(state)
    transport = if state.ca, do: [cacertfile: state.ca], else: []

    with {:ok, origin} <- gateway_origin(state.gateway_url),
         {:ok, %{"capability" => capability, "session_id" => session_id}} <-
           state.bootstrap.(URI.to_string(%{origin | path: "/runner/bootstrap"}),
             transport_opts: transport,
             attempts: state.bootstrap_attempts,
             interval: to_timeout(second: 5)
           ),
         {:ok, _client} <-
           state.start_client.(
             url: URI.to_string(%{origin | scheme: "wss", path: "/runner/websocket"}),
             capability: capability,
             session_id: session_id,
             outbox_path: state.paths.outbox,
             owner: self(),
             transport_opts: transport,
             name: @client
           ),
         {:ok, loopback} <- start_loopback(state, capability) do
      {:noreply, %{state | loopback: loopback}}
    else
      _ -> {:stop, :start_failed, state}
    end
  end

  # Codex reaches Clay's tools here; the project's path, and so its key, is fixed.
  defp start_loopback(state, capability) do
    key = Project.key(%Project{slug: "", dir: state.paths.project})
    Loopback.start_link(Keyword.merge(state.loopback_opts, key: key, capability: capability))
  end

  # The gateway's TLS listener, from its origin or its WebSocket URL.
  defp gateway_origin(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port}}
      when scheme in ["https", "wss"] and is_binary(host) and host != "" ->
        {:ok, %URI{scheme: "https", host: host, port: port}}

      _ ->
        :error
    end
  end

  # The gateway is verified against the CA from the environment; S3 requests
  # keep the system store.
  defp write_ca(%{ca_pem: pem} = state) when is_binary(pem) and pem != "" do
    File.write!(state.paths.ca, pem)
    %{state | ca: state.paths.ca}
  end

  defp write_ca(state), do: state

  @impl GenServer
  def handle_info({:runner_command, _client, _command}, %{exiting: seq} = state)
      when is_integer(seq),
      do: {:noreply, state}

  def handle_info({:runner_command, _client, %{"seq" => seq}}, %{received: received} = state)
      when seq <= received,
      do: {:noreply, state}

  def handle_info({:runner_command, _client, %{"seq" => seq} = command}, state),
    do: noreply(command(command, %{state | received: seq}))

  def handle_info({:runner_event_ack, _client, ack}, state),
    do: noreply(%{state | event_ack: max(ack, state.event_ack)})

  def handle_info({:runner_error, _client, :outbox_lost}, state),
    do: {:stop, :outbox_lost, state}

  def handle_info({port, {:data, {kind, chunk}}}, %{job: %{port: port} = job} = state) do
    line = job.partial <> chunk

    cond do
      byte_size(line) > Clay.Process.agent_line() ->
        Clay.Process.stop(port)
        noreply(codex_ended(state, :killed))

      kind == :noeol ->
        {:noreply, put_job(state, partial: line)}

      true ->
        state = put_job(state, partial: "")

        case Jason.decode(line) do
          {:ok, %{} = event} -> noreply(Enum.reduce(Codex.decode(event), state, &act/2))
          _ -> {:noreply, state}
        end
    end
  end

  # 124 and 125: Codex was stopped at the turn deadline or its output limit.
  def handle_info({port, {:exit_status, status}}, %{job: %{port: port}} = state),
    do: noreply(codex_ended(state, if(status in [124, 125], do: :killed, else: :exited)))

  def handle_info({ref, result}, %{job: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    noreply(finished(result, put_job(state, task: nil)))
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{job: %{task: %Task{ref: ref}}} = state),
    do: noreply(finished({:error, {:crashed, reason}}, put_job(state, task: nil)))

  def handle_info({:heartbeat, ref}, %{job: %{kind: :turn, heartbeat: ref}} = state) do
    {:ok, _} = Client.emit(@client, "progress", %{})
    {:noreply, put_job(state, heartbeat: heartbeat(state))}
  end

  def handle_info({:answer_timeout, ref}, %{job: %{kind: :turn, timer: ref}} = state),
    do: noreply(finish_turn(state))

  def handle_info({ref, {kind, payload}}, %{photo: {ref, _photo}} = state) do
    Process.demonitor(ref, [:flush])
    {:ok, _} = Client.emit(@client, kind, payload)
    noreply(next_photo(%{state | photo: nil}))
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{photo: {ref, photo}} = state) do
    refused = %{"key" => photo["key"], "part" => photo["part"], "reason" => "unavailable"}
    {:ok, _} = Client.emit(@client, "fit_claim_refused", refused)
    noreply(next_photo(%{state | photo: nil}))
  end

  def handle_info({:heartbeat, ref}, %{photo_heartbeat: ref} = state) do
    state = %{state | photo_heartbeat: nil}

    if state.photo do
      {:ok, _} = Client.emit(@client, "progress", %{})
      {:noreply, photo_heartbeat(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info(:drained, state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_cast({:asked, question}, state),
    do: {:noreply, %{state | recap: Recap.add(state.recap, :agent, question)}}

  # A normal stop doesn't take a linked process with it.
  @impl GenServer
  def terminate(_reason, %{loopback: loopback}) when is_pid(loopback),
    do: GenServer.stop(loopback)

  def terminate(_reason, _state), do: :ok

  # Once its last event commits, a driver that is exiting stops.
  defp noreply(%{exiting: seq, event_ack: ack} = state) when is_integer(seq) and ack >= seq,
    do: {:stop, :normal, state}

  defp noreply(state), do: {:noreply, state}

  # ---- commands ----------------------------------------------------------

  defp command(%{"kind" => kind} = command, state) when kind in ~w(restore turn),
    do: advance(%{state | queue: state.queue ++ [command]})

  # A turn still queued, say behind a long restore, is acknowledged unrun.
  defp command(%{"seq" => seq, "kind" => "stop"}, state) do
    {dropped, queue} = Enum.split_with(state.queue, &(&1["kind"] == "turn"))
    state = %{state | queue: queue}

    state =
      case state.job do
        %{kind: :turn, port: port} when is_port(port) ->
          Clay.Process.stop(port)
          codex_ended(state, :killed)

        %{kind: :turn, phase: :packing} ->
          Loopback.kill(state.loopback)
          state

        _ ->
          state
      end

    dropped |> Enum.reduce(state, &complete(&2, &1["seq"])) |> complete(seq)
  end

  defp command(%{"seq" => seq, "kind" => "stage", "payload" => stage}, state) do
    state =
      case state.job do
        %{kind: :turn, phase: :staging} -> post(state, stage)
        _ -> state
      end

    complete(state, seq)
  end

  defp command(%{"seq" => seq, "kind" => "checkpoint", "payload" => answer}, state) do
    state =
      case {state.job, answer} do
        {%{kind: :turn, phase: :promoting}, _answer} -> finish_turn(state)
        {%{kind: :turn, phase: :staging}, %{"reason" => _}} -> finish_turn(state)
        _stale -> state
      end

    complete(state, seq)
  end

  # Checked at once, even mid-turn, since its signed GET expires, after any
  # photo already being checked, and acknowledged as it arrives, so it never
  # holds up a turn's acknowledgements; its answer is the `fit_claim` or
  # `fit_claim_refused` event.
  defp command(%{"seq" => seq, "kind" => "fit_photo", "payload" => photo}, state) do
    %{state | photos: :queue.in(photo, state.photos)}
    |> next_photo()
    |> photo_heartbeat()
    |> complete(seq)
  end

  defp command(%{"seq" => seq}, state), do: complete(state, seq)

  # A finished command is acknowledged once every command before it is.
  defp complete(state, seq), do: acknowledge(%{state | done: MapSet.put(state.done, seq)})

  defp acknowledge(%{acked: acked} = state) do
    next = acked + 1

    if MapSet.member?(state.done, next) do
      {:ok, _} = Client.acknowledge(@client, next)
      acknowledge(%{state | acked: next, done: MapSet.delete(state.done, next)})
    else
      state
    end
  end

  defp advance(%{job: nil, queue: [command | queue]} = state),
    do: start(command, %{state | queue: queue})

  defp advance(state), do: state

  defp start(%{"seq" => seq, "kind" => "restore"}, %{project: %Project{}} = state),
    do: state |> complete(seq) |> advance()

  defp start(%{"seq" => seq, "kind" => "restore", "payload" => restore}, state) do
    %{paths: paths, max_restore: limit} = state
    task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> restore(restore, paths, limit) end)
    %{state | job: %{kind: :restore, seq: seq, task: task}}
  end

  defp start(%{"kind" => "turn"}, %{project: nil} = state), do: exit_with(state, "not_restored")

  defp start(%{"seq" => seq, "kind" => "turn", "payload" => turn}, state) do
    thread = thread_path(state.project)
    if turn["fresh"], do: drop_thread(state.project)
    recap = if turn["fresh"], do: [], else: state.recap

    job = %{
      kind: :turn,
      seq: seq,
      text: turn["text"],
      message: turn["text"],
      thread: if(turn["fresh"], do: nil, else: saved_thread(thread)),
      # Whether this run's thread got anywhere: one that didn't is no use to replace.
      worked: false,
      restarts: 0,
      phase: :running,
      port: nil,
      partial: "",
      reply: nil,
      task: nil,
      archive: nil,
      key: nil,
      error: nil,
      timer: nil,
      heartbeat: nil
    }

    state = %{state | job: job, recap: Recap.add(recap, :user, turn["text"])}
    :ok = Loopback.open(state.loopback, state.project)
    open_codex(put_job(state, heartbeat: heartbeat(state)))
  end

  defp finished(result, %{job: %{kind: :restore, seq: seq}} = state) do
    case result do
      {:ok, project} ->
        # Settings reads only this file, so a restore without them renders
        # with the defaults.
        Application.put_env(:clay, :settings_file, state.paths.settings)

        %{state | project: project, recap: Recap.read(project), job: nil}
        |> complete(seq)
        |> advance()

      error ->
        Logger.warning(%{event: :worker_restore_failed, reason: inspect(error)})
        exit_with(state, "restore_failed")
    end
  end

  defp finished(result, %{job: %{kind: :turn, phase: :packing}} = state),
    do: packed(state, result)

  defp finished(result, %{job: %{kind: :turn, phase: :posting}} = state),
    do: posted(state, result)

  defp finished(_result, state), do: state

  # Tells control why, then stops once that event commits (or after 30 s).
  defp exit_with(state, reason) do
    {:ok, seq} = Client.emit(@client, "stopped", %{"reason" => reason})
    Process.send_after(self(), :drained, @drain)
    %{state | exiting: seq, job: nil, queue: []}
  end

  # ---- restore -----------------------------------------------------------

  defp restore(%{"version" => 0} = restore, paths, _limit) do
    with :ok <- File.mkdir_p(paths.project),
         {:ok, project} <- project(restore, paths),
         :ok <- write_source(project, restore["source"]),
         :ok <- write_settings(restore["settings"], paths.settings) do
      {:ok, project}
    end
  end

  defp restore(%{"url" => url} = restore, paths, limit) do
    with :ok <- Download.get(url, paths.restore, limit),
         :ok <- Archive.unpack(paths.restore, paths.project),
         {:ok, project} <- project(restore, paths),
         :ok <- write_settings(restore["settings"], paths.settings) do
      File.rm(paths.restore)
      {:ok, project}
    end
  end

  defp restore(_restore, _paths, _limit), do: {:error, :no_checkpoint_url}

  defp project(%{"slug" => slug, "main" => main}, paths) do
    project = %Project{dir: paths.project, slug: slug, main: main}

    case Projects.safe_path(project, main) do
      {:ok, _path} -> {:ok, project}
      :error -> {:error, :invalid_main}
    end
  end

  defp write_source(_project, nil), do: :ok

  defp write_source(project, source) do
    {:ok, path} = Projects.safe_path(project, project.main)

    with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, source)
  end

  # The session's copy of the tenant's printer and fits; `:settings_file`
  # points here once the restore is done.
  defp write_settings(nil, _path), do: :ok
  defp write_settings(settings, path), do: File.write(path, settings)

  # ---- turn --------------------------------------------------------------

  defp open_codex(%{job: job, project: project} = state) do
    case Codex.command(project, job.text, job.thread, []) do
      {:ok, {exe, args, env}} ->
        env = if state.ca, do: env ++ [{"SSL_CERT_FILE", state.ca}], else: env

        port =
          Clay.Process.open("/bin/sh", ["-c", ~s(exec "$0" "$@" < /dev/null), exe | args],
            line: Clay.Process.max_line(),
            max_output: Clay.Process.agent_output(),
            cd: project.dir,
            env: env,
            timeout: state.turn_timeout,
            # The code-mode host needs the release's large address space; the
            # task's memory limit bounds the agent's own shell commands.
            address_space: :infinity
          )

        put_job(state, port: port, partial: "")

      {:error, error} ->
        Logger.warning(%{event: :worker_turn_not_started, reason: inspect(error)})
        codex_ended(state, :exited)
    end
  end

  defp act({:session, id}, state) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         path = thread_path(state.project),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      File.write(path, id)
    end

    state
  end

  defp act({:text, text}, state) do
    emit_text("chat", text)
    state |> put_job(reply: text) |> worked(:agent, text)
  end

  defp act({:tool, name, summary}, state) do
    text = if summary in [nil, ""], do: name, else: "#{name}: #{summary}"
    emit_text("progress", text)
    worked(state, :tool, text)
  end

  defp act({:done, nil}, state), do: put_job(state, error: nil)

  # A saved thread Codex no longer has is dropped and the turn retried once
  # with the user's message. One Codex found full is resumed, so Codex
  # compacts it first, unless its rollout has grown too large to keep. That
  # one, and one the gateway refused as too large, is replaced by a fresh one
  # that starts from the recap. Any other error waits for Codex to exit, and
  # only the last one is shown; a turn that completes clears it, so a
  # reconnect that worked shows nothing.
  defp act({:done, error}, %{job: job, project: project} = state) when is_binary(error) do
    thread = saved_thread(thread_path(project))

    cond do
      is_binary(job.thread) and Backend.stale_session?(error) ->
        restart(state, job.message)

      is_binary(thread) and Hosted.context_full?(error) ->
        if Hosted.compactable?(project, thread),
          do: make_room(state, thread),
          else: start_over(state)

      (is_binary(job.thread) or job.worked) and Hosted.thread_too_large?(error) ->
        start_over(state)

      true ->
        put_job(state, error: "Agent error: " <> error)
    end
  end

  defp act(_action, state), do: state

  defp worked(state, role, text),
    do: put_job(%{state | recap: Recap.add(state.recap, role, text)}, worked: true)

  # A round trip too large for any thread would make room until the turn's
  # deadline, so a turn compacts or starts over at most twice in all.
  defp make_room(%{job: %{restarts: @restarts}} = state, _thread),
    do: put_job(state, error: @outgrown)

  defp make_room(%{job: job} = state, thread) do
    emit_text("progress", "Summarizing the conversation to make room: it grew too large.")
    Clay.Process.stop(job.port)

    state
    |> put_job(restarts: job.restarts + 1, text: @carry_on, thread: thread, port: nil, error: nil)
    |> open_codex()
  end

  defp start_over(%{job: %{restarts: @restarts}} = state), do: put_job(state, error: @outgrown)

  defp start_over(%{job: job} = state) do
    emit_text(
      "progress",
      "Started a fresh conversation from a summary: the last one grew too large."
    )

    state
    |> put_job(restarts: job.restarts + 1)
    |> restart(Recap.prompt(state.recap, job.message))
  end

  defp restart(%{job: job} = state, text) do
    Clay.Process.stop(job.port)
    drop_thread(state.project)

    state
    |> put_job(text: text, thread: nil, worked: false, port: nil, error: nil)
    |> open_codex()
  end

  # `how` is :killed after stop, an output limit or the deadline, else :exited.
  defp codex_ended(%{project: project, job: job} = state, how) do
    if job.error, do: emit_text("chat", job.error)
    Recap.write(project, state.recap)

    %{loopback: loopback, settle: settle, settle_timeout: settle_timeout, settle_fun: settle_fun} =
      state

    %{paths: %{checkpoint: archive}} = state
    grace = if how == :killed, do: 0, else: state.drain_grace
    ca = state.ca

    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        # Unlinked, so a drain that raises leaves the cut to finish.
        cut =
          if how == :killed,
            do: Task.Supervisor.async_nolink(Clay.TaskSup, fn -> cancel_model_request(ca) end)

        drain(loopback, grace, settle)
        # The request's own timeouts bound the wait.
        if cut, do: Task.await(cut, :infinity)
        settle_fun.(project, job.reply, settle_timeout)
        Archive.pack(project.dir, archive)
      end)

    put_job(state, port: nil, partial: "", phase: :packing, task: task, error: nil)
  end

  # A killed Codex can leave its model request running at the gateway, which
  # admits one per session. 204 says it was cut and settled; anything else
  # explains a next request refused `request_in_flight`.
  defp cancel_model_request(ca) do
    credentials = Clay.Runner.Worker.credentials!()

    result =
      Req.delete(credentials[:gateway_url] <> "/responses",
        auth: {:bearer, credentials[:capability]},
        retry: false,
        redirect: false,
        receive_timeout: to_timeout(second: 10),
        connect_options: [
          timeout: to_timeout(second: 5),
          transport_opts: if(ca, do: [cacertfile: ca], else: [])
        ]
      )

    case result do
      {:ok, %{status: 204}} ->
        :ok

      {:ok, %{status: status}} ->
        Logger.warning(%{event: :worker_model_cut_failed, status: status})

      {:error, _} ->
        Logger.warning(%{event: :worker_model_cut_failed})
    end
  end

  # Nothing may still change the project while it's packed. Killing a process
  # closes the ports of the commands it started, and their supervisors take up
  # to a second more to stop them, so the open commands are recorded before
  # each kill and waited on after. A call killed midway can leave a tool
  # half-applied (a .scad with no scene entry), which the next turn's `scene`
  # shows.
  defp drain(loopback, grace, settle) do
    :ok = Loopback.close(loopback)
    open = Clay.Process.os_pids()
    called = Loopback.await(loopback, grace)
    History.settle(settle)
    drawing = Clay.Process.os_pids()
    History.stop_thumbnails()
    Clay.Process.await_exit(Enum.uniq(open ++ called ++ drawing), to_timeout(second: 5))
  end

  # An archive the wire won't take (over 300,000,000 bytes) isn't kept either.
  defp packed(state, {:ok, %{sha256: sha, size: size} = archive}) do
    case Client.emit(@client, "checkpoint", %{"sha256" => sha, "size" => size}) do
      {:ok, _} -> put_job(state, phase: :staging, archive: archive, timer: answer_timer(state))
      error -> not_kept(state, error)
    end
  end

  defp packed(state, error), do: not_kept(state, error)

  defp not_kept(state, reason) do
    Logger.warning(%{event: :worker_checkpoint_not_packed, reason: inspect(reason)})
    emit_text("chat", "Clay couldn't save this version of the project.")
    finish_turn(state)
  end

  # Control signed the fields and S3 checks them, so only their shape matters
  # here, and whose archive they name: a late stage for an earlier turn's
  # archive is passed over, and this turn waits for its own.
  defp post(%{job: job} = state, %{"url" => url, "fields" => fields}) do
    with {:ok, %{"key" => key} = fields} when is_binary(key) <- Jason.decode(fields),
         true <- Enum.all?(fields, fn {_name, value} -> is_binary(value) end),
         {:archive, true} <-
           {:archive, fields["x-amz-checksum-sha256"] == checksum(job.archive.sha256)} do
      path = job.archive.path

      task =
        Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
          file = {File.stream!(path, 65_536), filename: "checkpoint.tar.zst"}

          Req.post(url,
            form_multipart: Enum.to_list(fields) ++ [{"file", file}],
            retry: false,
            redirect: false,
            decode_body: false,
            receive_timeout: to_timeout(minute: 5)
          )
        end)

      put_job(state, phase: :posting, task: task, key: key)
    else
      {:archive, false} -> state
      _ -> finish_turn(state)
    end
  end

  defp checksum(sha256), do: sha256 |> Base.decode16!(case: :lower) |> Base.encode64()

  defp posted(%{job: job} = state, {:ok, %{status: status}}) when status in 200..299 do
    artifact = %{
      "key" => job.key,
      "sha256" => job.archive.sha256,
      "size" => job.archive.size,
      "name" => "checkpoint"
    }

    case Client.emit(@client, "artifact", artifact) do
      {:ok, _} -> put_job(state, phase: :promoting, timer: answer_timer(state))
      {:error, _} -> finish_turn(state)
    end
  end

  defp posted(state, result) do
    Logger.warning(%{event: :worker_checkpoint_not_staged, reason: inspect(result)})
    finish_turn(state)
  end

  defp finish_turn(%{job: %{kind: :turn} = job} = state) do
    if job.task, do: Task.shutdown(job.task, :brutal_kill)
    {:ok, _} = Client.emit(@client, "turn_completed", %{})
    %{state | job: nil} |> complete(job.seq) |> advance()
  end

  defp put_job(state, fields), do: %{state | job: Map.merge(state.job, Map.new(fields))}

  # Timer messages carry a ref the job must still hold, so stale ones are ignored.
  defp heartbeat(state) do
    ref = make_ref()
    Process.send_after(self(), {:heartbeat, ref}, state.heartbeat)
    ref
  end

  # One photo is checked at a time, so a burst of them can't starve the
  # turn's Codex of memory.
  defp next_photo(%{photo: nil} = state) do
    case :queue.out(state.photos) do
      {{:value, photo}, photos} ->
        dir = state.paths.uploads
        task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> FitPhoto.check(photo, dir) end)
        %{state | photo: {task.ref, photo}, photos: photos}

      {:empty, _photos} ->
        state
    end
  end

  defp next_photo(state), do: state

  # A photo check keeps the session from its idle stop as a turn does.
  defp photo_heartbeat(%{photo_heartbeat: nil} = state),
    do: %{state | photo_heartbeat: heartbeat(state)}

  defp photo_heartbeat(state), do: state

  defp answer_timer(state) do
    ref = make_ref()
    Process.send_after(self(), {:answer_timeout, ref}, state.answer_timeout)
    ref
  end

  defp thread_path(project), do: Path.join(Hosted.home(project), "clay-thread")

  # A thread left behind stops riding in every checkpoint.
  defp drop_thread(project) do
    path = thread_path(project)
    if thread = saved_thread(path), do: Hosted.forget_thread(project, thread)
    File.rm(path)
  end

  # The agent can write this file too, so only a UUID is passed to `resume`.
  defp saved_thread(path) do
    with {:ok, id} <- File.read(path),
         {:ok, id} <- Ecto.UUID.cast(String.trim(id)) do
      id
    else
      _ -> nil
    end
  end

  @doc """
  An entry `Clay.Chat.append/3` made on the worker, from any process. A
  `question` (from `ask_user`) goes to control's chat as `chat {text}`: the
  question, then its options numbered. It enters the recap too, so an answer
  like "2" keeps its meaning after a fresh thread. Every other kind is
  dropped.
  """
  @spec chat(map()) :: :ok
  def chat(%{"kind" => "question", "text" => question} = entry) do
    options =
      for {option, n} <- Enum.with_index(entry["options"] || [], 1),
          do: "#{n}. #{option_label(option)}"

    text = Enum.join([question, Enum.join(options, "\n")], "\n\n")

    if GenServer.whereis(@client) do
      emit_text("chat", text)
      GenServer.cast(__MODULE__, {:asked, text})
    end

    :ok
  end

  def chat(_entry), do: :ok

  defp option_label(%{"label" => label}), do: label
  defp option_label(label), do: to_string(label)

  # Text the wire takes: no NUL, cut to fit the payload limit.
  defp emit_text(kind, text) do
    text = String.replace(text, <<0>>, "")
    emit_text(kind, text, @max_text)
  end

  defp emit_text(_kind, "", _limit), do: :ok

  defp emit_text(kind, text, limit) do
    text = truncate(text, limit)

    case Client.emit(@client, kind, %{"text" => text}) do
      {:ok, _} -> :ok
      {:error, :invalid_payload} when limit > 1 -> emit_text(kind, text, div(limit, 2))
      {:error, _} -> :ok
    end
  end

  defp truncate(text, limit) when byte_size(text) <= limit, do: text

  defp truncate(text, limit) do
    text = binary_part(text, 0, limit)
    if String.valid?(text), do: text, else: truncate(text, limit - 1)
  end
end
