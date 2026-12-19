defmodule Clay.Runner.Dispatch do
  @moduledoc """
  Sends a hosted message to its project's design session.

  `turn/3` admits through `Clay.Sandbox.Launcher.design/2` as the project
  tenant's only user, then waits until the attempt's session is active and
  its worker has bootstrapped: the launcher opens the row once the task is
  known, and the gateway's exchange binds the worker's address to it. An
  attempt that is stopping is waited out and a new one admitted; so is a
  session no longer active, with under five minutes of lease left, whose
  worker said `stopped` (it has exited), or whose worker didn't bootstrap
  within its token's five minutes, once `Launcher.stop/1` ends it. All
  waiting together is bounded at three minutes (`:bound`), polling every
  second (`:interval`).

  A session's first turn restores the project: the writer lease
  (`Clay.Storage.Checkpoints.acquire/3`, which gives a session back the lease
  it holds, so a crash between the two is retried), then `restore` with the
  lease's base version and, above version 0, a signed GET of that
  checkpoint; at version 0 the project's main file goes as `source`, or the
  starter when it isn't UTF-8 text of at most 48 KiB (no more of it is
  read). `settings` carries the tenant's printer and fits
  (`Clay.Settings.export/1`) as the session starts, so a fit saved later
  reaches the next session; when the payload has no room for them beside a
  large main file they're left out, and that session renders with the
  default fits. Only `Clay.Agent` writes `restore`, and there is one per
  project, so no session lock is needed. Then `turn {text, fresh?}`.

  Options: `:fresh`, `:deadline` (the agent's, in monotonic milliseconds),
  `:bound`, `:interval`, `:lease_margin` (three minutes), and `:cancelled?`,
  a function the waits call between polls: when it returns true the
  dispatch stops with `{:error, :cancelled}`.

  `poll/2` takes one look for a caller that waits between looks itself, as
  the fit-photo job does by snoozing (`Clay.FitClaims.PhotoJob`).
  """

  import Ecto.Query
  require Logger

  alias Clay.{Project, Projects, Repo, Runner, Settings}
  alias Clay.Accounts.{Scope, User}
  alias Clay.Sandbox.{Attempt, Launcher}
  alias Clay.Sessions.Session
  alias Clay.Storage.Checkpoints

  @bound to_timeout(minute: 3)
  @interval to_timeout(second: 1)
  @min_lease to_timeout(minute: 5)
  @bootstrap_window to_timeout(minute: 5)
  @lease_margin to_timeout(minute: 3)
  @max_source 49_152

  @type dispatched :: %{
          session_id: Ecto.UUID.t(),
          seq: pos_integer(),
          deadline: integer(),
          limit: :turn | :lease
        }

  @doc """
  Writes the turn, restoring the project first in a new session. Returns the
  session, the turn command's sequence and the turn's deadline: the agent's
  (`limit: :turn`), or three minutes before the session's lease ends when
  that comes first (`limit: :lease`).
  """
  @spec turn(Project.t(), String.t(), keyword()) :: {:ok, dispatched()} | {:error, term()}
  def turn(%Project{} = project, text, opts \\ []) do
    until = System.monotonic_time(:millisecond) + Keyword.get(opts, :bound, @bound)

    with {:ok, scope} <- scope(project),
         {:ok, session} <- admit(scope, project, until, opts),
         :ok <- restore(session, project),
         {:ok, seq} <- Runner.command(session.id, "turn", turn_payload(text, opts)) do
      {deadline, limit} = deadline(session, opts)
      {:ok, %{session_id: session.id, seq: seq, deadline: deadline, limit: limit}}
    end
  end

  @doc """
  One look at the project's design session, without waiting: admitted as
  `turn/3` admits, it is `{:ok, session}` once it can take a command, and
  `:wait` while it launches, bootstraps or stops (one that can't be used is
  stopped, as `turn/3` does). It restores nothing. `:min_lease` is the lease
  a session needs left to be used (five minutes).
  """
  @spec poll(Project.t(), keyword()) :: {:ok, Session.t()} | :wait | {:error, term()}
  def poll(%Project{} = project, opts \\ []) do
    with {:ok, scope} <- scope(project),
         {:ok, attempt} <- Launcher.design(scope, project) do
      case look(attempt, Keyword.get(opts, :min_lease, @min_lease)) do
        :ended -> :wait
        looked -> looked
      end
    end
  end

  @doc "The fixed sentence the chat shows for a dispatch that failed with `reason`."
  @spec refusal(term()) :: String.t()
  def refusal(:session_inflight),
    do:
      "Another project is using your design session. It closes 10 minutes after that project's last turn; send your message again then."

  def refusal(:timeout), do: "Clay couldn't start a design session. Try again in a moment."

  def refusal(:admission_disabled),
    do: "Clay isn't starting design sessions right now. Try again later."

  def refusal(reason) when reason in [:free_account, :read_only, :account_not_found],
    do: "Your plan doesn't include design sessions right now."

  def refusal(:insufficient_credits),
    do: "Your account doesn't have enough credits left to start a design session."

  def refusal(:sandbox_cap),
    do: "Your account has used its design session time for this period."

  def refusal(:concurrency_cap),
    do: "Your account already has as many design sessions running as it allows."

  def refusal(:project_cap),
    do: "Your trial covers one AI project, so this one can't start a design session."

  def refusal(:forbidden), do: "You can't start a design session for this project."

  def refusal(:invalid_payload),
    do: "That message is too long to send to the design session. Shorten it and try again."

  def refusal(reason)
      when reason in [:writer_conflict, :no_checkpoint, :inactive_session, :invalid_main],
      do: "Clay couldn't load this project into the design session. Try again in a moment."

  def refusal(_reason), do: refusal(:timeout)

  # users.tenant_id is unique: a hosted tenant has one user.
  defp scope(project) do
    case Repo.one(from u in User, where: u.tenant_id == ^project.tenant_id) do
      %User{} = user -> {:ok, Scope.for_user(user)}
      nil -> {:error, :forbidden}
    end
  end

  defp admit(scope, project, until, opts) do
    with {:ok, attempt} <- Launcher.design(scope, project),
         do: await(scope, project, attempt.id, until, opts)
  end

  defp await(scope, project, attempt_id, until, opts) do
    case look(Repo.get!(Attempt, attempt_id), @min_lease) do
      :ended -> admit(scope, project, until, opts)
      :wait -> with :ok <- pause(until, opts), do: await(scope, project, attempt_id, until, opts)
      looked -> looked
    end
  end

  defp look(attempt, min_lease) do
    session = Repo.get(Session, attempt.session_id)

    cond do
      attempt.terminal_at ->
        :ended

      attempt.stop_requested_at ->
        :wait

      usable?(session, min_lease) ->
        {:ok, session}

      bootstrapping?(session, min_lease) ->
        :wait

      # Ended, too close to its lease's end, its worker gone, or never
      # bootstrapped: a fresh one replaces it.
      session ->
        with {:ok, _} <- Launcher.stop(attempt.id), do: :wait

      # Not launched yet.
      true ->
        :wait
    end
  end

  defp usable?(%Session{state: :active, source_ip: ip} = session, min_lease) when is_binary(ip),
    do: lease_left(session) >= min_lease and not stopped?(session)

  defp usable?(_session, _min_lease), do: false

  defp bootstrapping?(%Session{state: :active, source_ip: nil} = session, min_lease),
    do:
      lease_left(session) >= min_lease and
        DateTime.diff(DateTime.utc_now(), session.inserted_at, :millisecond) < @bootstrap_window

  defp bootstrapping?(_session, _min_lease), do: false

  # The worker exits once it says `stopped`, before reconcile sees the task go.
  defp stopped?(session),
    do:
      Repo.exists?(
        from e in "worker_events",
          where: e.session_id == type(^session.id, Ecto.UUID) and e.kind == "stopped"
      )

  defp lease_left(session),
    do: DateTime.diff(session.lease_expires_at, DateTime.utc_now(), :millisecond)

  defp pause(until, opts) do
    left = until - System.monotonic_time(:millisecond)

    if left <= 0 do
      {:error, :timeout}
    else
      Process.sleep(min(Keyword.get(opts, :interval, @interval), left))
      if Keyword.get(opts, :cancelled?, fn -> false end).(), do: {:error, :cancelled}, else: :ok
    end
  end

  defp restore(session, project) do
    restored? =
      Repo.exists?(
        from c in "worker_commands",
          where: c.session_id == type(^session.id, Ecto.UUID) and c.kind == "restore"
      )

    if restored? do
      :ok
    else
      with {:ok, lease} <- Checkpoints.acquire(session, project, session.id),
           {:ok, restore} <- restore(session, project, lease.base_version),
           {:ok, settings} <- Settings.export(session),
           {:ok, _seq} <- restore_command(session, restore, settings) do
        :ok
      end
    end
  end

  # Settings go unless they are what leaves no room: the restore fits
  # without them and not with them.
  defp restore_command(session, restore, settings) do
    with_settings = Map.put(restore, "settings", settings)

    if fits?(with_settings) or not fits?(restore) do
      Runner.command(session.id, "restore", with_settings)
    else
      Logger.warning(%{event: :worker_settings_left_out, session_id: session.id})
      Runner.command(session.id, "restore", restore)
    end
  end

  defp fits?(restore), do: match?({:ok, _}, Runner.Payload.encode("restore", restore, :command))

  defp restore(_session, project, 0),
    do: {:ok, Map.put(checkpoint(project, 0), "source", source(project))}

  defp restore(session, project, version) do
    with {:ok, url} <- Checkpoints.presign_download(session, project),
         do: {:ok, Map.put(checkpoint(project, version), "url", url)}
  end

  defp checkpoint(project, version),
    do: %{"version" => version, "slug" => project.slug, "main" => main(project)}

  defp main(%Project{main: main}) when is_binary(main), do: main
  defp main(project), do: project.slug <> ".scad"

  defp source(project) do
    with {:ok, path} <- Projects.safe_path(project, main(project)),
         {:ok, source} <- File.open(path, [:read, :binary], &read_source/1),
         true <- Runner.Protocol.text?(source, @max_source) do
      source
    else
      _ -> Projects.starter_scad(project.title || project.slug)
    end
  end

  # One byte past the limit is enough to refuse a larger file.
  defp read_source(file) do
    case IO.binread(file, @max_source + 1) do
      :eof -> ""
      read -> read
    end
  end

  defp turn_payload(text, opts) do
    turn = %{"text" => String.replace(text, <<0>>, "")}
    if opts[:fresh], do: Map.put(turn, "fresh", true), else: turn
  end

  defp deadline(session, opts) do
    margin = Keyword.get(opts, :lease_margin, @lease_margin)
    lease = System.monotonic_time(:millisecond) + lease_left(session) - margin
    agent = opts[:deadline]

    if agent && agent <= lease, do: {agent, :turn}, else: {lease, :lease}
  end
end
