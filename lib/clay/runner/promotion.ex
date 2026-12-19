defmodule Clay.Runner.Promotion do
  @moduledoc """
  The checkpoints consumer: promotes the checkpoint a hosted worker packs at
  the end of each turn.

  An event's turn is the command just past the last `command_ack` the worker
  wrote before it: the driver holds a turn's acknowledgement, and every one
  after it, until the turn completes. The turn runs until a `turn_completed`
  follows the event. The consumer answers an event only when that turn is a
  `turn` command still running, checked under the session's lock, which every
  event append takes too. So no answer is written for a turn that has ended,
  and a promotion always commits before its turn's `turn_completed`.

  The worker emits `checkpoint {sha256, size}`. The first such event since
  its last acknowledgement gets `stage {url, fields}`: a POST policy from
  `Clay.Storage.Checkpoints.presign_upload/6` under the session's own writer
  lease, for exactly that SHA-256 and size. Later ones get nothing, so a turn
  gets one stage.

  The worker POSTs the archive and emits `artifact` with the staged key. Only
  an artifact whose key is the one in the session's latest `stage` command,
  written after its turn and with no `checkpoint` command after it, is
  promoted, so a stage gets at most one answer. `Checkpoints.promote/6` HEADs
  the key and checks its size and SHA-256 before it copies, with the session
  as the actor, so a session that is screened out, killed or expired can't
  promote. The base version is the one in the session's latest `checkpoint
  {version}` command, or its `restore` command's: never the project's current
  version. The promotion, a `Clay.Storage.Mirror` run for control's copy of
  the project, the `checkpoint {version}` answer and the cursor commit
  together; a refusal rolls that back, and a second transaction
  answers `checkpoint {reason}` and moves the cursor, then a `storage_cap`
  refusal posts a chat status. A storage error that may pass leaves the event
  for the next run. Locks are taken cursor row, then project row, then
  session row. Once either answer commits, the staged object is deleted.

  A stage the worker never answers is deleted at the `command_ack` of its
  turn, whatever the session's state: nothing can promote it after that, so
  a worker can't park an archive per turn. A session that ends mid-turn
  leaves its stage to the bucket's `staging/` expiry.

  Every other event, and any event for a session that is no longer active,
  is passed over and the cursor moves past it.
  """

  import Ecto.Query
  require Logger

  alias Clay.{Chat, Project, Repo, Runner, Storage}
  alias Clay.Projects.Record
  alias Clay.Runner.Cursors
  alias Clay.Sessions.Session
  alias Clay.Storage.{Checkpoints, Mirror}

  @consumer "checkpoints"
  @storage_cap "Clay couldn't save this version: your account is out of storage. Delete projects you no longer need to make room."

  @doc "The consumer's `Clay.Runner.Consumer` child, which takes `:deadline`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Clay.Runner.Consumer.child_spec(
      [id: __MODULE__, consumer: @consumer, consume: &consume/2] ++ opts
    )
  end

  @doc """
  Consumes the session's events past its cursor, one acting event per
  transaction. Returns `:ok` once caught up, or `{:error, reason}` when a
  storage error that may pass stopped it before an event. Takes the
  `Clay.Runner.Consumer` options `:planning` and `:pass_over`; a passed-over
  event is skipped.
  """
  @spec consume(Ecto.UUID.t(), keyword()) :: :ok | {:error, term()}
  def consume(session_id, opts \\ []) do
    cursor = Cursors.get(@consumer, session_id)

    with {:ok, [_ | _] = events} <- Runner.events(session_id, cursor, verify_artifacts: false),
         {seq, plan} = next(session_id, events, opts),
         :ok <- commit(session_id, cursor, seq, plan) do
      consume(session_id, opts)
    else
      {:ok, []} -> :ok
      {:error, :cursor_moved} -> consume(session_id, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  # The first event that acts, or the last one read when none does.
  defp next(session_id, events, opts) do
    Enum.find_value(events, {List.last(events)["seq"], :skip}, fn %{"seq" => seq} = event ->
      case plan(session_id, event, opts) do
        :skip -> nil
        plan -> {seq, plan}
      end
    end)
  end

  defp plan(session_id, %{"seq" => seq} = event, opts) do
    with false <- Keyword.get(opts, :pass_over) == seq,
         plan when plan != :skip <- plan(session_id, event) do
      Keyword.get(opts, :planning, fn _seq -> :ok end).(seq)
      plan
    else
      _ -> :skip
    end
  end

  defp plan(session_id, %{"seq" => seq, "kind" => "checkpoint", "payload" => payload}) do
    answerable(
      {:stage,
       %{session_id: session_id, seq: seq, sha256: payload["sha256"], size: payload["size"]}}
    )
  end

  defp plan(session_id, %{
         "seq" => seq,
         "kind" => "artifact",
         "payload" => %{"key" => key} = payload
       }) do
    answerable(
      {:promote,
       %{
         session_id: session_id,
         seq: seq,
         key: key,
         sha256: payload["sha256"],
         size: payload["size"]
       }}
    )
  end

  defp plan(session_id, %{
         "seq" => seq,
         "kind" => "command_ack",
         "payload" => %{"command_seq" => turn}
       }) do
    with true <- command?(session_id, turn, "turn"),
         {:ok, key} <- unanswered_stage(session_id, turn) do
      {:discard, %{session_id: session_id, seq: seq, key: key}}
    else
      _ -> :skip
    end
  end

  defp plan(_session_id, _event), do: :skip

  defp answerable(plan), do: if(open(plan) == :ok, do: plan, else: :skip)

  defp commit(session_id, cursor, seq, :skip), do: skip(session_id, cursor, seq)

  defp commit(session_id, cursor, seq, {:discard, %{key: key}}) do
    with :ok <- skip(session_id, cursor, seq), do: delete_staged(key)
  end

  defp commit(session_id, cursor, seq, {:stage, event} = plan) do
    case Cursors.advance(@consumer, session_id, cursor, seq, fn -> stage(event) end) do
      {:ok, _key} -> :ok
      {:error, :cursor_moved} = error -> error
      {:error, :skip} -> skip(session_id, cursor, seq)
      {:error, reason} -> retry_or_refuse(session_id, cursor, seq, plan, reason)
    end
  end

  defp commit(session_id, cursor, seq, {:promote, claim} = plan) do
    result =
      case Cursors.advance(@consumer, session_id, cursor, seq, fn -> promote(claim) end) do
        {:ok, _version} -> :ok
        {:error, :cursor_moved} = error -> error
        {:error, :skip} -> skip(session_id, cursor, seq)
        {:error, reason} -> retry_or_refuse(session_id, cursor, seq, plan, reason)
      end

    if result == :ok, do: delete_staged(claim.key)
    result
  end

  defp retry_or_refuse(session_id, cursor, seq, plan, reason) do
    if retry?(reason),
      do: {:error, reason},
      else: refuse(session_id, cursor, seq, plan, reason)
  end

  defp skip(session_id, cursor, seq) do
    with {:ok, nil} <- Cursors.advance(@consumer, session_id, cursor, seq, fn -> {:ok, nil} end),
         do: :ok
  end

  defp stage(%{session_id: id, sha256: sha, size: size} = event) do
    with {:ok, record, session} <- lock(id),
         :ok <- open({:stage, event}),
         {:ok, post} <-
           Checkpoints.presign_upload(session, project(record), token(record, session), sha, size),
         {:ok, _seq} <-
           Runner.command(id, "stage", %{
             "url" => post.url,
             "fields" => Jason.encode!(post.fields)
           }) do
      {:ok, post.key}
    end
  end

  defp promote(%{session_id: id} = claim) do
    with {:ok, record, session} <- lock(id),
         :ok <- open({:promote, claim}),
         {:ok, base} <- base_version(id),
         {:ok, %{version: version}} <-
           Checkpoints.promote(
             session,
             project(record),
             token(record, session),
             base,
             Map.take(claim, [:key, :sha256, :size])
           ),
         {:ok, _job} <- Mirror.enqueue(record.id),
         {:ok, _seq} <- Runner.command(id, "checkpoint", %{"version" => version}) do
      {:ok, version}
    end
  end

  # The refused stage or promotion rolled back; this answers it instead,
  # unless the session is no longer active or its event can't be answered now.
  # The chat hears of a full account once that answer commits.
  defp refuse(session_id, cursor, seq, plan, reason) do
    answer = fn ->
      with {:ok, record, _session} <- lock(session_id),
           :ok <- open(plan),
           {:ok, _seq} <- Runner.command(session_id, "checkpoint", %{"reason" => name(reason)}) do
        {:ok, record}
      else
        {:error, :skip} -> {:ok, nil}
        error -> error
      end
    end

    case Cursors.advance(@consumer, session_id, cursor, seq, answer) do
      {:ok, %Record{} = record} when reason == :storage_cap ->
        Chat.append(project(record), :status, text: @storage_cap, level: "error")
        :ok

      {:ok, _answered} ->
        :ok

      error ->
        error
    end
  end

  # The project row, then the session row, locked; only an active session
  # with a live lease on a project of its own tenant goes on.
  defp lock(session_id) do
    with %Session{project_id: project_id} <- Repo.get(Session, session_id),
         %Record{} = record <-
           Repo.one(from p in Record, where: p.id == ^project_id, lock: "FOR UPDATE"),
         {%Session{state: :active} = session, true} <-
           Repo.one(
             from s in Session,
               where: s.id == ^session_id,
               lock: "FOR UPDATE",
               select:
                 {s, fragment("? AT TIME ZONE 'UTC' > clock_timestamp()", s.lease_expires_at)}
           ),
         true <- record.tenant_id == session.tenant_id do
      {:ok, record, session}
    else
      _ -> {:error, :skip}
    end
  end

  # Whether the plan's event can still be answered: its turn runs yet, and
  # the event is that turn's first checkpoint, or an artifact naming the
  # turn's unanswered stage.
  defp open({:stage, %{session_id: id, seq: seq}}) do
    with {:ok, _turn} <- turn(id, seq, ["checkpoint"]), do: :ok
  end

  defp open({:promote, %{session_id: id, seq: seq, key: key}}) do
    with {:ok, turn} <- turn(id, seq, []),
         {:ok, ^key} <- unanswered_stage(id, turn) do
      :ok
    else
      _ -> {:error, :skip}
    end
  end

  # The event's running turn (see the moduledoc). When an event of a kind in
  # `once` came after the same acknowledgement, this one isn't the turn's first.
  defp turn(session_id, event_seq, once) do
    with {:ok, acked} <- acked_before(session_id, event_seq, once),
         true <- command?(session_id, acked + 1, "turn"),
         false <- completed_after?(session_id, event_seq) do
      {:ok, acked + 1}
    else
      _ -> {:error, :skip}
    end
  end

  defp acked_before(session_id, event_seq, once) do
    Repo.one(
      from e in "worker_events",
        where:
          e.session_id == type(^session_id, Ecto.UUID) and e.seq < ^event_seq and
            e.kind in ^["command_ack" | once],
        order_by: [desc: e.seq],
        limit: 1,
        select: {e.kind, e.payload}
    )
    |> case do
      nil -> {:ok, 0}
      {"command_ack", %{"command_seq" => acked}} -> {:ok, acked}
      _earlier -> {:error, :skip}
    end
  end

  defp command?(session_id, seq, kind) do
    Repo.exists?(
      from c in "worker_commands",
        where: c.session_id == type(^session_id, Ecto.UUID) and c.seq == ^seq and c.kind == ^kind
    )
  end

  defp completed_after?(session_id, event_seq) do
    Repo.exists?(
      from e in "worker_events",
        where:
          e.session_id == type(^session_id, Ecto.UUID) and e.seq > ^event_seq and
            e.kind == "turn_completed"
    )
  end

  # The key of the session's latest stage command, when that stage was
  # written after `turn` and no checkpoint command has answered it.
  defp unanswered_stage(session_id, turn) do
    with %{seq: stage, payload: %{"fields" => fields}} when stage > turn <-
           latest(session_id, ["stage"]),
         {:ok, %{"key" => key}} when is_binary(key) <- Jason.decode(fields),
         answer = latest(session_id, ["checkpoint"]),
         true <- answer == nil or answer.seq < stage do
      {:ok, key}
    else
      _ -> {:error, :skip}
    end
  end

  defp base_version(session_id) do
    Repo.one(
      from c in "worker_commands",
        where:
          c.session_id == type(^session_id, Ecto.UUID) and c.kind in ["restore", "checkpoint"] and
            not is_nil(fragment("?->'version'", c.payload)),
        order_by: [desc: c.seq],
        limit: 1,
        select: fragment("(?->>'version')::bigint", c.payload)
    )
    |> case do
      nil -> {:error, :no_restore}
      version -> {:ok, version}
    end
  end

  defp latest(session_id, kinds) do
    Repo.one(
      from c in "worker_commands",
        where: c.session_id == type(^session_id, Ecto.UUID) and c.kind in ^kinds,
        order_by: [desc: c.seq],
        limit: 1,
        select: %{seq: c.seq, payload: c.payload}
    )
  end

  defp project(record),
    do: %Project{id: record.id, tenant_id: record.tenant_id, slug: record.slug, dir: record.dir}

  defp token(%Record{storage_lease_session_id: id} = record, %Session{id: id}),
    do: record.storage_lease_token

  defp token(_record, _session), do: nil

  defp retry?({:s3, status}), do: status >= 500 or status in [408, 429]
  defp retry?(:copy_failed), do: true
  defp retry?(:aws_credentials_unavailable), do: true
  defp retry?(reason), do: is_exception(reason)

  defp name(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp name(_reason), do: "unavailable"

  # The bucket keeps versions: its `staging/` rule removes the bytes a day
  # after the delete, or a day after upload when the delete failed.
  defp delete_staged(key) do
    case Storage.call(Storage.backend(), :delete, [key]) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(%{event: :staged_checkpoint_kept, reason: inspect(reason)})
        :ok
    end
  end
end
