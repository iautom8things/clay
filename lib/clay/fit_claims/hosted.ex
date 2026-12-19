defmodule Clay.FitClaims.Hosted do
  @moduledoc """
  Fit claims for hosted turns, which run on an untrusted worker.

  The browser stages the photo with purpose `%{"action" => "fit_claim",
  "part" => id}` (`Clay.Uploads.record/4`). The worker mat-checks it and emits
  a `fit_claim` event from `claim_event/3`. `consume/2` reads a session's
  events through `Clay.Runner.events/3`, skipping the artifact checks (a
  HEAD each) this consumer has no use for, and opens the claim only when the
  photo is one this project staged for that part, a HEAD of the staged object
  matches the event's size and SHA-256, and the part is printed in the
  project's current checkpoint. The mat check itself is the worker's word.

  At `turn_completed` the claim settles from trusted rows only: the scene
  objects are fingerprinted from the promoted checkpoints current when the
  turn command was written and when the database wrote the event
  (`Clay.Storage.CheckpointReader`), and the turn's cost is the session's
  ledger reservations made between those two times and settled by the time
  the event is read; while one is still open, the event waits for it, up to
  `"late_request_seconds"`. The event carries no payload, so a worker can only
  choose when a turn ends, never what it changed or cost. The checkpoint
  version is the claim's revision. A claim is open from when the database
  wrote its `fit_claim` event, and only claims open before the turn command
  can settle. Each is compared at most once per turn command
  (`checked_turn_at`), readable or not, so neither repeated `turn_completed`
  events nor fresh checkpoint versions buy a worker another comparison. The
  claim keeps the fingerprints of the checkpoint read last for it (`tree`), so
  a turn that starts from that checkpoint fetches only the one it ended on. A
  scene the worker wrote that raises as it parses, has an object without a
  string id or role or with a repeated id, or has an id, role or name the wire
  wouldn't take as text (`Clay.Runner.Protocol.text?/2`, 256 bytes), can't be
  read. A `fit_claim` the session already sent is passed over before any
  read. The worker must promote a turn's checkpoint before it emits
  `turn_completed`; a turn that ends first settles nothing.

  `Clay.FitClaims.PhotoJob` hands each staged photo to the project's design
  session (`fit_photo`). A worker whose check fails emits `fit_claim_refused
  {key, part, reason}` instead of `fit_claim`; for a photo this project
  staged for that part it posts fixed copy for the reason, never the
  worker's words, and for any other it posts nothing. The hosted inspector
  row and `Clay.FitClaims.Consumer` stay off until `"hosted"` is true in
  `config :clay, :fit_claims`.

  The cursor (`Clay.Runner.Cursors`, consumer `"fit_claims"`) moves in the
  same transaction as the claim, one event that acts at a time. Chat notices
  and the claim burst alert follow each commit. Each time hosted fit claims
  turn on, every session's cursor starts at its latest event
  (`start_cursors/0`), so no event written before then, or while they were
  off, is read.
  """

  import Ecto.Query
  require Logger

  alias Clay.{Chat, FitClaims, Project, Projects, Repo, Runner, Scene, Storage, Tracing, Uploads}
  alias Clay.Projects.Record
  alias Clay.Runner.{Cursors, Protocol}
  alias Clay.Sessions.Session
  alias Clay.Storage.{Checkpoint, CheckpointReader, Checkpoints}

  @consumer "fit_claims"
  @max_checkpoint 100_000_000
  @max_text 256
  # A scene with more objects is read again rather than kept on its claims.
  @max_kept_objects 1_000
  @unverified "Clay couldn't verify that photo. Take a new one with this part on the mat."
  @unreadable "Clay couldn't read this project's saved version, so this part can't take a fit claim right now."
  @too_large "This project is too big for Clay to compare its versions, so its parts can't take fit claims."
  @unfinished "Clay couldn't finish checking this claim, so it isn't open. Try again in a while."
  # What the chat says for each reason a worker gives for refusing a photo
  # (Clay.Runner.FitPhoto); any other reason gets @unverified.
  @refused %{
    "unreadable" =>
      "Clay couldn't read that photo. Take a new one, a JPEG, PNG, WebP or HEIC photo, with this part on the mat.",
    "no_mat" =>
      "Clay couldn't find the mat in that photo. Photograph the whole mat from straight above, with all four black corner squares in the frame and this part on it.",
    "not_flat" =>
      "The mat wasn't lying flat in that photo. Flatten it and take the photo again from straight above.",
    "unavailable" => "Clay couldn't check that photo just now. Try again in a few minutes."
  }

  @doc """
  On the worker: the `fit_claim` event payload for `upload`, a staged-upload
  record with purpose `fit_claim`, once its bytes at project path `photo` pass
  the mat check. `{:error, message}` says how to retake it.
  """
  @spec claim_event(Project.t(), map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def claim_event(
        %Project{} = project,
        %{"key" => key, "purpose" => %{"action" => "fit_claim", "part" => part}},
        photo
      ) do
    with {:ok, mat} <- Tracing.check_mat(project, photo),
         {:ok, path} <- Projects.safe_path(project, photo),
         {:ok, data} <- File.read(path) do
      {:ok,
       %{
         "key" => key,
         "sha256" => Storage.sha256(data),
         "size" => byte_size(data),
         "part" => part,
         "paper" => mat["paper"]
       }}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "no photo #{inspect(photo)} in the project"}
    end
  end

  @doc """
  The project's own record of a photo staged for a fit claim on `part`
  (`Clay.Uploads.record/4`), or nil.
  """
  @spec staged_upload(Project.t(), String.t(), String.t()) :: map() | nil
  def staged_upload(%Project{} = project, key, part) do
    Repo.one(
      from e in "chat_events",
        where:
          e.project_id == type(^project.id, Ecto.UUID) and
            fragment("?->'staged_upload'->>'key'", e.entry) == ^key and
            fragment("?->'staged_upload'->'purpose'->>'action'", e.entry) == "fit_claim" and
            fragment("?->'staged_upload'->'purpose'->>'part'", e.entry) == ^part,
        select: fragment("?->'staged_upload'", e.entry),
        limit: 1
    )
  end

  @doc """
  Whether the session's worker has answered the photo staged at `key` for a
  claim on `part`, with a `fit_claim` or a `fit_claim_refused` event naming
  both, which `consume/2` posts an entry for.
  """
  @spec answered?(Ecto.UUID.t(), String.t(), String.t()) :: boolean()
  def answered?(session_id, key, part),
    do:
      Enum.any?(["fit_claim", "fit_claim_refused"], fn kind ->
        Repo.exists?(
          from e in keyed(kind, session_id, key),
            where: fragment("?->>'part'", e.payload) == ^part
        )
      end)

  @doc """
  Posts the answer the claim sheet waits for when no claim opens on `part`:
  a `fit_claim` chat entry saying `message`.
  """
  @spec refuse(Project.t(), String.t(), String.t()) :: map()
  def refuse(%Project{} = project, part, message),
    do: Chat.append(project, :fit_claim, refusal(part, message))

  @doc """
  Consumes the session's committed events since its cursor.

  Each event's storage reads (HEADs, checkpoint GETs and their
  decompression) run outside any transaction. The first event that opens,
  refuses or settles a claim then commits in its own transaction, with the
  events passed over before it, and only then are the events after it read:
  the transaction locks the cursor, checks no other consumer moved it, and
  moves it. So a run that stops keeps every event it acted on, and a turn
  reads the checkpoint the turn before it ended on from the claims that kept
  it. The run also keeps the last checkpoint it read, so events on one
  checkpoint read it once.

  Returns `:ok` once caught up. A storage error that may pass (a transport
  error, a 5xx, a throttle) stops before its event, so the next attempt reads
  it again; it comes back as `{:error, reason}`, as does a turn whose model
  requests the gateway hasn't settled yet. A permanent one (a missing object,
  another 4xx, a HEAD without a checksum, a checkpoint that won't parse)
  refuses the claim or settles nothing, and the cursor moves on. So does an
  event whose claim raises as it opens or settles: it is refused or marked
  compared instead. Only a database error that may pass (`transient?/1`) is
  raised for the next attempt.

  Options:

    * `:stall` - how long one event's reads may run (default `:infinity`).
      One that runs longer stops the run before it, and `consume/2` returns
      `{:error, {:stalled, seq}}`.
    * `:pass_over` - the seq of an event that stalled before. It is refused,
      or its turn's claims are marked compared, without any reads.
    * `:planning` - a function given an event's seq before its reads start,
      so a caller that stops the run knows which event it was on.
  """
  @spec consume(Ecto.UUID.t(), keyword()) :: :ok | {:error, term()}
  def consume(session_id, opts \\ []), do: consume(session_id, opts, nil)

  defp consume(session_id, opts, memo) do
    cursor = Cursors.get(@consumer, session_id)

    with {:ok, [_ | _] = events} <- Runner.events(session_id, cursor, verify_artifacts: false),
         {plans, stop, memo} = prepare(session_id, events, opts, memo),
         :ok <- commit(session_id, cursor, plans) do
      if stop, do: {:error, stop}, else: consume(session_id, opts, memo)
    else
      {:ok, []} -> :ok
      {:error, :cursor_moved} -> consume(session_id, opts, memo)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Starts this consumer's cursors as it turns on (`Clay.Runner.Cursors.start/1`)."
  @spec start_cursors() :: {:ok, boolean()}
  def start_cursors, do: Cursors.start(@consumer)

  @doc "Sessions with events past this consumer's cursor (`Clay.Runner.Cursors.pending/2`)."
  @spec pending(DateTime.t() | nil) :: [Ecto.UUID.t()]
  def pending(since \\ nil), do: Cursors.pending(@consumer, since)

  defdelegate transient?(error), to: Clay.Runner.Consumer

  # The plans of the events up to the first that acts, latest first; why a
  # retry stopped the run before one, if it did; and the checkpoint read last.
  defp prepare(session_id, events, opts, memo) do
    context = session_project(session_id)

    Enum.reduce_while(events, {[], nil, memo}, fn %{"seq" => seq} = event, {plans, nil, memo} ->
      case plan_within(context, event, opts, memo) do
        {:retry, reason} -> {:halt, {plans, reason, memo}}
        :skip -> {:cont, {[{seq, :skip} | plans], nil, memo}}
        plan -> {:halt, {[{seq, plan} | plans], nil, last_read(plan, memo)}}
      end
    end)
  end

  defp last_read({_kind, %{read: read}}, _memo), do: read
  defp last_read(_plan, memo), do: memo

  # The latest plan is the one that acts, if any does; the cursor moves past
  # the events passed over before it in the same transaction.
  defp commit(_session_id, _cursor, []), do: :ok

  defp commit(session_id, cursor, [{seq, plan} | _passed]) do
    with {:ok, notices} <- transact(session_id, cursor, seq, plan), do: post(notices)
  end

  # A claim that raises as it opens or settles would raise on every attempt,
  # so its event falls back to what a permanent storage error does. A database
  # error that may pass is raised, so the event is read again, and so is a
  # canceled query, which the consumer counts against the event.
  defp transact(session_id, cursor, seq, plan) do
    advance(session_id, cursor, seq, plan)
  rescue
    error ->
      if transient?(error) or canceled?(error), do: reraise(error, __STACKTRACE__)

      Logger.error(%{
        event: :fit_claim_event_failed,
        session_id: session_id,
        seq: seq,
        error: Exception.message(error)
      })

      advance(session_id, cursor, seq, fallback(plan))
  end

  defp canceled?(%Postgrex.Error{postgres: %{pg_code: "57014"}}), do: true
  defp canceled?(_error), do: false

  defp advance(session_id, cursor, seq, plan),
    do: Cursors.advance(@consumer, session_id, cursor, seq, fn -> {:ok, run(plan)} end)

  defp fallback({:open, %{project: project, claim: claim}}),
    do: {:refuse, %{project: project, part: claim["part"], message: @unverified}}

  defp fallback({:settle, turn}), do: {:checked, turn}
  defp fallback(_plan), do: :skip

  defp session_project(session_id) do
    with %Session{} = session <- Repo.get(Session, session_id),
         %Record{} = record <- Repo.get(Record, session.project_id),
         true <- record.tenant_id == session.tenant_id do
      {:ok, session,
       %Project{id: record.id, tenant_id: record.tenant_id, slug: record.slug, dir: record.dir}}
    else
      _ -> :error
    end
  end

  defp plan({:ok, session, project}, %{"seq" => seq, "kind" => "fit_claim"} = event, memo) do
    claim = event["payload"]

    with :ok <- first_send(session.id, seq, "fit_claim", claim),
         {:ok, upload} <- staged(project, claim),
         :ok <- verify_photo(upload, claim),
         :ok <- FitClaims.check_open(project, claim["part"], claim["sha256"]),
         {:ok, read} <- current(project, memo) do
      {:open, %{project: project, claim: claim, at: written_at(session.id, seq), read: read}}
    else
      :replay ->
        :skip

      {:retry, reason} ->
        {:retry, reason}

      {:error, reason} ->
        {:refuse, %{project: project, part: claim["part"], message: refusal(reason)}}
    end
  end

  # Settles from the checkpoints at both ends of the turn, at most once per
  # claim and turn command, so repeated events cost a few queries.
  defp plan({:ok, session, project}, %{"seq" => seq, "kind" => "turn_completed"}, memo) do
    with {:ok, started, completed} <- turn_window(session.id, seq),
         %Checkpoint{version: version} = later <- checkpoint_at(project, completed),
         earlier = checkpoint_at(project, started),
         true <- earlier == nil or earlier.version != version,
         true <- Repo.exists?(unchecked(project, started)),
         :ok <- requests_settled(session, started, completed) do
      turn = %{project: project, version: version, started: started, completed: completed}
      compare(session, turn, earlier, later, memo)
    else
      {:retry, reason} -> {:retry, reason}
      _ -> :skip
    end
  end

  # The worker's word that the photo failed its check: fixed copy for the
  # reason, and only for a photo this project staged for that part.
  defp plan(
         {:ok, session, project},
         %{"seq" => seq, "kind" => "fit_claim_refused"} = event,
         _memo
       ) do
    %{"key" => key, "part" => part, "reason" => reason} = refused = event["payload"]

    with :ok <- first_send(session.id, seq, "fit_claim_refused", refused),
         %{} <- staged_upload(project, key, part) do
      {:refuse, %{project: project, part: part, message: Map.get(@refused, reason, @unverified)}}
    else
      _ -> :skip
    end
  end

  defp plan(_context, _event, _memo), do: :skip

  # The events that read storage do it in a task that `:stall` bounds; one
  # that outlasts it stops the run before it. The consumer passes it over
  # once it has stalled, crashed its run or met the deadline three times, so
  # no slow path a worker can trigger holds the session for good.
  defp plan_within(context, %{"seq" => seq, "kind" => kind} = event, opts, memo)
       when kind in ["fit_claim", "fit_claim_refused", "turn_completed"] do
    if seq == opts[:pass_over] do
      passed_over(context, event)
    else
      Keyword.get(opts, :planning, fn _seq -> :ok end).(seq)
      task = Task.async(fn -> plan(context, event, memo) end)

      await_read = Application.get_env(:clay, :fit_claim_read_wait, &Task.yield/2)

      case await_read.(task, Keyword.get(opts, :stall, :infinity)) ||
             Task.shutdown(task, :brutal_kill) do
        {:ok, plan} -> plan
        nil -> {:retry, {:stalled, seq}}
      end
    end
  end

  defp plan_within(_context, _event, _opts, _memo), do: :skip

  # What the event gets once passed over, without its reads: the claim is
  # refused, or the turn's claims are marked compared.
  defp passed_over({:ok, _session, project}, %{"kind" => "fit_claim", "payload" => claim}),
    do: {:refuse, %{project: project, part: claim["part"], message: @unfinished}}

  defp passed_over(
         {:ok, _session, project},
         %{"kind" => "fit_claim_refused", "payload" => %{"part" => part, "reason" => reason}}
       ),
       do:
         {:refuse,
          %{project: project, part: part, message: Map.get(@refused, reason, @unverified)}}

  defp passed_over({:ok, session, project}, %{"seq" => seq, "kind" => "turn_completed"}) do
    case turn_window(session.id, seq) do
      {:ok, started, _completed} -> {:checked, %{project: project, started: started}}
      :no_turn -> :skip
    end
  end

  defp passed_over(_context, _event), do: :skip

  defp refusal(message) when is_binary(message), do: message

  defp refusal(reason) when reason in [:checkpoint_too_large, :body_too_large, :too_many_sources],
    do: @too_large

  defp refusal(_reason), do: @unreadable

  # A checkpoint that can't be read stays that way, so the claims are marked
  # compared for the turn all the same.
  defp compare(session, %{project: project} = turn, earlier, later, memo) do
    with {:ok, before} <- earlier_tree(turn, earlier, memo),
         {:ok, now} <- tree(project, later, memo) do
      {:settle,
       Map.merge(turn, %{
         changed: FitClaims.changed(before.fingerprints, now.fingerprints),
         reservations: reservations(session, turn.started, turn.completed),
         read: {later.sha256, now}
       })}
    else
      {:retry, reason} ->
        {:retry, reason}

      {:error, reason} ->
        Logger.warning(%{event: :fit_claim_unsettled, session_id: session.id, reason: reason})
        {:checked, turn}
    end
  end

  defp run({:open, %{project: project, claim: %{"part" => part} = claim} = open}) do
    {_sha, %{objects: objects}} = open.read

    case FitClaims.open_checked(project, objects, %{
           part_id: part,
           photo: claim["key"],
           photo_sha256: claim["sha256"],
           paper: claim["paper"],
           inserted_at: open.at,
           tree: kept(open.read)
         }) do
      {:ok, opened} ->
        name = FitClaims.part_name(objects, part)

        [
          {:alert, opened},
          {project, :fit_claim,
           %{
             tone: "pass",
             part: part,
             opened: true,
             title: "Fit claim open: #{name}",
             text: "The next change to #{name} alone settles it."
           }}
        ]

      {:error, message} ->
        run({:refuse, %{project: project, part: part, message: message}})
    end
  end

  defp run({:refuse, %{project: project, part: part, message: message}}),
    do: [{project, :fit_claim, refusal(part, message)}]

  defp run({:settle, %{project: project, read: {_sha, %{objects: objects}}} = turn}) do
    result =
      FitClaims.settle_changed(
        project,
        objects,
        turn.changed,
        turn.reservations,
        turn.version,
        turn.started
      )

    run({:checked, turn})

    case result do
      :none -> []
      {:ok, claim} -> [{project, :fit_claim, FitClaims.chat_entry(objects, claim)}]
      {:error, claim, msg} -> [{project, :fit_claim, FitClaims.chat_entry(objects, claim, msg)}]
    end
  end

  defp run({:checked, %{project: project, started: started} = turn}) do
    Repo.update_all(unchecked(project, started),
      set: [checked_turn_at: started, tree: kept(turn[:read])]
    )

    []
  end

  defp run(:skip), do: []

  defp refusal(part, message),
    do: %{tone: "warn", part: part, opened: false, title: "No fit claim yet", text: message}

  defp post(notices) do
    Enum.each(notices, fn
      {:alert, claim} -> FitClaims.alert_on_burst(claim)
      {project, kind, fields} -> Chat.append(project, kind, fields)
    end)
  end

  # The worker sends a staged photo's claim, or its refusal, once. A copy of
  # one the session already sent is passed over before any storage read,
  # whatever became of it. Earlier sends are found by key
  # (`worker_events_fit_claim_key`, `worker_events_fit_claim_refused_key`).
  defp first_send(session_id, seq, kind, %{"key" => key} = payload) do
    sent? =
      Repo.exists?(
        from e in keyed(kind, session_id, key),
          where: e.seq < ^seq and e.payload == type(^payload, :map)
      )

    if sent?, do: :replay, else: :ok
  end

  # The session's events of `kind` that name `key`. The kind is a literal, so
  # its partial index on the key serves every plan of the query.
  defp keyed(kind, session_id, key) do
    events =
      case kind do
        "fit_claim" -> from e in "worker_events", where: e.kind == "fit_claim"
        "fit_claim_refused" -> from e in "worker_events", where: e.kind == "fit_claim_refused"
      end

    from e in events,
      where:
        e.session_id == type(^session_id, Ecto.UUID) and fragment("?->>'key'", e.payload) == ^key
  end

  # The project's own record of the upload, written by the control plane when
  # the browser finished staging it for this part.
  defp staged(project, %{"key" => key, "part" => part, "paper" => paper}) do
    upload = staged_upload(project, key, part)

    if upload && paper in ~w(letter a4) && Uploads.image_type?(upload["client_name"] || ""),
      do: {:ok, upload},
      else: {:error, @unverified}
  end

  defp verify_photo(upload, claim) do
    with {:ok, limit} <- Uploads.byte_limit(upload["client_name"]),
         {:ok, %{size: size, sha256: sha}} <-
           storage(Uploads.backend(), :head, claim["key"]),
         true <- size == claim["size"] and sha == claim["sha256"] and size <= limit do
      :ok
    else
      {:retry, reason} -> {:retry, reason}
      _ -> {:error, @unverified}
    end
  end

  # A missing object, a refused request or a HEAD without a checksum stays
  # that way, so the event is passed over; any other storage error may pass.
  defp storage(backend, operation, key) do
    case Storage.call(backend, operation, [key]) do
      {:ok, result} -> {:ok, result}
      {:error, reason} when reason in [:not_found, :enoent] -> {:error, :not_found}
      {:error, reason} -> if permanent?(reason), do: {:error, reason}, else: {:retry, reason}
    end
  end

  defp permanent?({:s3, status}), do: status in 400..499 and status not in [408, 429]
  defp permanent?(reason), do: reason in [:missing_checksum, :invalid_key]

  # Open claims a turn whose command was written at `started` could settle,
  # and that no turn command since then has been compared for. Commands only
  # get later, in a session and across a project's sessions, so each claim is
  # compared once per command whichever session's worker ends it.
  defp unchecked(project, started), do: FitClaims.settleable(project.id, started)

  # From the turn command the control plane wrote last before the event, to
  # when the database wrote the event (`clock_timestamp()`, as it wrote the
  # command).
  defp turn_window(session_id, seq) do
    completed = written_at(session_id, seq)

    started =
      completed &&
        Repo.one(
          from c in "worker_commands",
            where:
              c.session_id == type(^session_id, Ecto.UUID) and c.kind == "turn" and
                c.inserted_at <= ^completed,
            order_by: [desc: c.seq],
            limit: 1,
            select: type(c.inserted_at, :utc_datetime_usec)
        )

    if started, do: {:ok, started, completed}, else: :no_turn
  end

  defp written_at(session_id, seq) do
    Repo.one(
      from e in "worker_events",
        where: e.session_id == type(^session_id, Ecto.UUID) and e.seq == ^seq,
        select: type(e.inserted_at, :utc_datetime_usec)
    )
  end

  defp checkpoint_at(project, at) do
    Repo.one(
      from c in Checkpoint,
        where: c.project_id == ^project.id and c.inserted_at <= ^at,
        order_by: [desc: c.version],
        limit: 1
    )
  end

  # The gateway may settle the turn's last model request just after the event
  # commits, so a turn with a request still open waits for it, for up to
  # `"late_request_seconds"` after the event. One still open then is left out.
  defp requests_settled(session, started, completed) do
    open? =
      Repo.exists?(
        from r in "usage_reservations",
          where:
            r.tenant_id == type(^session.tenant_id, Ecto.UUID) and
              r.session_id == type(^session.id, Ecto.UUID) and r.state == "reserved" and
              not r.fit and r.inserted_at >= ^started and r.inserted_at <= ^completed
      )

    wait = Application.fetch_env!(:clay, :fit_claims)["late_request_seconds"]

    if open? and DateTime.diff(DateTime.utc_now(), completed) < wait,
      do: {:retry, :turn_requests_open},
      else: :ok
  end

  # The session's model requests made inside the window and settled by now.
  defp reservations(session, started, completed) do
    Repo.all(
      from r in "usage_reservations",
        where:
          r.session_id == type(^session.id, Ecto.UUID) and
            r.tenant_id == type(^session.tenant_id, Ecto.UUID) and r.state == "settled" and
            not r.fit and r.inserted_at >= ^started and r.inserted_at <= ^completed,
        select: type(r.id, Ecto.UUID)
    )
  end

  # The project's current checkpoint and its tree.
  defp current(project, memo) do
    case Repo.one(
           from c in Checkpoint,
             where: c.project_id == ^project.id,
             order_by: [desc: c.version],
             limit: 1
         ) do
      nil ->
        {:error, "Save a version of this project before claiming a part."}

      %Checkpoint{sha256: sha} = checkpoint ->
        with {:ok, tree} <- tree(project, checkpoint, memo), do: {:ok, {sha, tree}}
    end
  end

  # The turn's earlier tree from a claim that kept it when it last read that
  # checkpoint, or read now.
  defp earlier_tree(%{project: project}, nil, memo), do: tree(project, nil, memo)

  defp earlier_tree(
         %{project: project, started: started},
         %Checkpoint{sha256: sha} = earlier,
         memo
       ) do
    case Repo.one(
           from c in unchecked(project, started),
             where: fragment("?->>'sha256'", c.tree) == ^sha,
             select: fragment("?->'prints'", c.tree),
             limit: 1
         ) do
      %{} = prints ->
        {:ok, %{fingerprints: Map.new(prints, fn {id, p} -> {id, Base.decode64!(p)} end)}}

      nil ->
        tree(project, earlier, memo)
    end
  end

  # What a claim keeps of a checkpoint read for it.
  defp kept({sha, %{fingerprints: prints}}) when map_size(prints) <= @max_kept_objects,
    do: %{"sha256" => sha, "prints" => Map.new(prints, fn {id, p} -> {id, Base.encode64(p)} end)}

  defp kept(_read), do: nil

  # The scene objects and their fingerprints in a promoted checkpoint, or in
  # `memo`, the run's last read, when that is the same one; no checkpoint is
  # an empty project.
  defp tree(_project, nil, _memo), do: {:ok, %{objects: [], fingerprints: %{}}}
  defp tree(_project, %Checkpoint{sha256: sha}, {sha, tree}), do: {:ok, tree}

  defp tree(project, %Checkpoint{sha256: sha, size: size}, _memo) do
    key = Checkpoints.checkpoint_key(project.id, sha)

    with true <- size <= @max_checkpoint || {:error, :checkpoint_too_large},
         {:ok, data} <- storage(Storage.backend(), :get, key),
         true <- Storage.sha256(data) == sha || {:error, :object_mismatch},
         {:ok, %{files: files, bodies: bodies}} <- CheckpointReader.read(data, &keep?/1) do
      contents(project, files, bodies)
    else
      {:retry, reason} -> {:retry, reason}
      {:error, :not_found} -> {:error, :checkpoint_missing}
      {:error, reason} -> {:error, reason}
    end
  end

  defp keep?(path),
    do: path in ~w(.clay/scene.json .clay/project.json) or String.ends_with?(path, ".scad")

  # The worker wrote these files, and the scene code that parses them was
  # written for the user's own, so a scene that raises is one that can't be
  # read, like any other.
  defp contents(project, files, bodies) do
    read = fn file ->
      case files do
        %{^file => hash} -> {hash, bodies[file]}
        _ -> nil
      end
    end

    with {:ok, objects} <- objects(project, files, bodies),
         {:ok, fingerprints} <- FitClaims.fingerprints(objects, read) do
      {:ok, %{objects: objects, fingerprints: fingerprints}}
    end
  rescue
    error ->
      Logger.warning(%{event: :fit_claim_scene_unreadable, error: Exception.message(error)})
      {:error, :scene_unreadable}
  end

  # Only a scene whose objects all have an id, role and name the wire would
  # take as text, ids not repeated: a change to an object that can't be told
  # apart could pass for a change to the claimed part, and ids, roles and
  # names reach queries and the chat as they are.
  defp objects(project, files, bodies) do
    with {:ok, objects} <- scene_objects(project, files, bodies),
         ids = Enum.map(objects, & &1.id),
         true <- Enum.all?(objects, &text?/1),
         true <- length(Enum.uniq(ids)) == length(ids) do
      {:ok, objects}
    else
      _ -> {:error, :scene_unreadable}
    end
  end

  defp scene_objects(project, files, bodies) do
    case bodies[".clay/scene.json"] do
      nil ->
        {:ok, implicit(project, files, bodies)}

      body ->
        case Jason.decode(body) do
          {:ok, %{} = map} -> {:ok, Scene.from_map(map).objects}
          _ -> :error
        end
    end
  end

  defp text?(%Scene.Object{id: id, role: role, name: name}),
    do: Enum.all?([id, role, name], &Protocol.text?(&1, @max_text))

  # A project without scene.json is its main .scad, as `Clay.Scene.load/1` has it.
  defp implicit(project, files, bodies) do
    meta =
      with body when is_binary(body) <- bodies[".clay/project.json"],
           {:ok, %{} = meta} <- Jason.decode(body),
           do: meta,
           else: (_ -> %{})

    main =
      meta["main"] ||
        Enum.find(["#{project.slug}.scad", "main.scad"], &Map.has_key?(files, &1))

    if is_binary(main) do
      [
        Scene.Object.with_defaults(%Scene.Object{
          id: "main",
          name: meta["title"] || project.slug,
          role: "part",
          source: %{"type" => "scad", "file" => main, "defines" => %{}},
          implicit?: true
        })
      ]
    else
      []
    end
  end
end
