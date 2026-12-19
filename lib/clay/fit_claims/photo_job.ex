defmodule Clay.FitClaims.PhotoJob do
  @moduledoc """
  Hands a photo staged for a hosted fit claim to the project's design session.

  The project page records the upload and queues this job, unique per key,
  in one transaction (`stage/4`), so the handoff outlives the page and a
  control restart. The job checks that the key is a photo this project
  staged for a claim on that part (`Clay.FitClaims.Hosted.staged_upload/3`),
  and cancels without a word otherwise.

  No run waits: each takes one look and snoozes, on its own queue, so photos
  never hold a slot that a launch or any other job needs. Until the session
  can take a command it looks every 2 seconds (`Clay.Runner.Dispatch.poll/2`,
  which admits as a turn does), for up to 3 minutes from the upload. It needs
  no restore or writer lease, and takes a session with any lease left, so a
  photo never stops one whose last turn is finishing. Then it signs a
  five-minute GET of the key on the upload storage (`Clay.Uploads.backend/0`),
  writes `fit_photo {key, url, name, part}`, and looks every 30 seconds until
  the worker answers with a `fit_claim` or `fit_claim_refused` naming the
  key and part, whose chat entry `Clay.FitClaims.Hosted` posts.

  Otherwise it posts the refusal the claim sheet waits for
  (`Clay.FitClaims.Hosted.refuse/3`): at once for an admission refusal or a
  staged upload already expired (`Clay.Uploads.expired?/2`, 7 days), and
  when the session can't start in 3 minutes, or ends, or 10 minutes pass
  after `fit_photo`, with no answer. So a photo is answered within minutes
  of its upload, long before the upload bucket deletes it, and nothing reads
  it after that: an open claim keeps only its key and SHA-256.

  A run that control stops midway stays executing, since Oban here runs no
  Lifeline; `recover/1` puts it back at boot.
  """

  use Oban.Worker,
    queue: :photos,
    max_attempts: 20,
    unique: [keys: [:key], period: :infinity, states: :all]

  import Ecto.Query

  alias Clay.{Chat, Project, Repo, Runner, Storage, Uploads}
  alias Clay.FitClaims.Hosted
  alias Clay.Projects.Record
  alias Clay.Runner.Dispatch
  alias Clay.Sessions.Session

  @look 2
  @snooze 30
  @start_wait to_timeout(minute: 3)
  @answer_wait to_timeout(minute: 10)
  @timeout to_timeout(second: 30)
  @max_name 256
  @closed "The design session closed before Clay checked that photo. Try again."
  @late "Clay couldn't check that photo in time. Try again."
  @expired "That photo expired before Clay could check it. Take it again."
  @unsent "Clay couldn't send that photo to the design session. Try again in a moment."
  @busy "Another project is using your design session, so Clay can't check this photo yet. " <>
          "The session closes 10 minutes after that project's last turn; try again then."

  @doc """
  Records the photo the browser staged for a claim on `part`, as
  `Clay.Uploads.record/4` does, and queues its handoff: both or neither.
  """
  @spec stage(Project.t(), map(), map(), String.t()) :: :ok | {:error, term()}
  def stage(%Project{} = project, metadata, entry, part) do
    purpose = %{"action" => "fit_claim", "part" => part}

    with {:ok, fields} <- Uploads.staged_entry(project, metadata, entry, purpose),
         {:ok, entries} <- Repo.transact(fn -> queue(project, metadata.key, part, fields) end) do
      Chat.announce(project, entries)
    end
  end

  defp queue(project, key, part, fields) do
    with {:ok, _job} <- Oban.insert(new(%{project_id: project.id, key: key, part: part})),
         do: {:ok, Chat.insert(project, [{:status, fields}])}
  end

  @doc """
  Puts back each run control stopped midway, due once any run of it would
  have timed out, so no two run at once. `Clay.RuntimeRecovery` calls it at
  boot with a time taken before Oban started: a run attempted since then is
  this boot's own, still going.
  """
  @spec recover(DateTime.t()) :: {non_neg_integer(), nil}
  def recover(%DateTime{} = booted_at) do
    worker = inspect(__MODULE__)
    rescue_after = div(2 * @timeout, 1000)

    Repo.update_all(
      from(j in Oban.Job,
        where: j.worker == ^worker and j.state == "executing" and j.attempted_at < ^booted_at,
        update: [
          set: [
            state: "scheduled",
            scheduled_at: datetime_add(j.attempted_at, ^rescue_after, "second")
          ]
        ]
      ),
      []
    )
  end

  @impl Oban.Worker
  def timeout(_job), do: @timeout

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => id, "key" => key, "part" => part}} = job) do
    with %Record{} = record <- Repo.get(Record, id),
         project = %Project{
           id: record.id,
           tenant_id: record.tenant_id,
           slug: record.slug,
           dir: record.dir
         },
         %{} = upload <- Hosted.staged_upload(project, key, part) do
      case sent(project, key) do
        nil -> send_photo(project, upload, part, job.inserted_at)
        {session_id, at} -> await_answer(project, session_id, at, key, part)
      end
    else
      _ -> {:cancel, :not_staged}
    end
  end

  # The window is checked before a look, which may launch a session: one
  # past it would launch a session only to refuse the photo.
  defp send_photo(project, upload, part, queued_at) do
    cond do
      Uploads.expired?(upload, nil) ->
        refuse(project, part, @expired)

      DateTime.diff(DateTime.utc_now(), queued_at, :millisecond) >= @start_wait ->
        refuse(project, part, Dispatch.refusal(:timeout))

      true ->
        case Dispatch.poll(project, min_lease: 0) do
          {:ok, session} -> write(project, session, upload, part)
          :wait -> {:snooze, @look}
          {:error, :session_inflight} -> refuse(project, part, @busy)
          {:error, reason} -> refuse(project, part, Dispatch.refusal(reason))
        end
    end
  end

  defp write(project, session, upload, part) do
    with {:ok, url} <- Storage.call(Uploads.backend(), :presign_get, [upload["key"]]),
         {:ok, _seq} <- Runner.command(session.id, "fit_photo", photo(upload, url, part)) do
      {:snooze, @snooze}
    else
      # It ended since the look; the next look admits another.
      {:error, :inactive_session} -> {:snooze, @look}
      {:error, _reason} -> refuse(project, part, @unsent)
    end
  end

  # An inactive session stays that way, and it took every event it will
  # ever have before it ended, so it is read before the answer is looked for.
  defp await_answer(project, session_id, at, key, part) do
    active? = active?(session_id)

    cond do
      Hosted.answered?(session_id, key, part) ->
        :ok

      not active? ->
        refuse(project, part, @closed)

      DateTime.diff(DateTime.utc_now(), at, :millisecond) >= @answer_wait ->
        refuse(project, part, @late)

      true ->
        {:snooze, @snooze}
    end
  end

  # The command this project's session took for the photo, found by its key.
  defp sent(project, key) do
    Repo.one(
      from c in "worker_commands",
        join: s in Session,
        on: s.id == type(c.session_id, Ecto.UUID),
        where:
          c.kind == "fit_photo" and fragment("?->>'key'", c.payload) == ^key and
            s.project_id == ^project.id,
        order_by: [desc: c.inserted_at],
        limit: 1,
        select: {type(c.session_id, Ecto.UUID), type(c.inserted_at, :utc_datetime_usec)}
    )
  end

  defp active?(session_id) do
    case Repo.get(Session, session_id) do
      %Session{state: :active, lease_expires_at: expires} ->
        DateTime.compare(expires, DateTime.utc_now()) == :gt

      _ ->
        false
    end
  end

  # The worker reads the name only for its extension, so one past the wire's
  # limit goes as a short one with the same extension.
  defp photo(upload, url, part) do
    name = upload["client_name"]
    name = if byte_size(name) <= @max_name, do: name, else: "photo" <> Path.extname(name)
    %{"key" => upload["key"], "url" => url, "name" => name, "part" => part}
  end

  defp refuse(project, part, message) do
    Hosted.refuse(project, part, message)
    :ok
  end
end
