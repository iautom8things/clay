defmodule Clay.Retention.ExportJob do
  @moduledoc """
  Builds account data exports in the background, one at a time.

  Each user has at most one export queued or running, and a tenant may start
  three an hour. A tenant's first build in the hour runs ahead of its repeats.
  The finished archive waits on local disk for an hour, then expires.
  """
  use Oban.Worker,
    queue: :exports,
    max_attempts: 1,
    unique: [
      period: :infinity,
      keys: [:user_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  import Ecto.Query
  alias Clay.{Authz, RateLimiter, Repo}
  alias Clay.Accounts.{Scope, User}
  alias Clay.Retention.Export

  @ttl to_timeout(hour: 1)
  @timeout to_timeout(minute: 15)
  @orphaned_after @timeout + to_timeout(minute: 5)
  @in_flight ~w(available scheduled executing retryable)
  @failed ~w(cancelled discarded)

  @doc """
  Returns the user's finished archive, or queues a build.

  Reports a failed or timed-out build once, so the next request starts afresh.
  """
  def request(%Scope{user: %User{id: user_id}, tenant_id: tenant_id} = scope) do
    with :ok <- Authz.authorize(scope, :read, {:tenant, tenant_id}) do
      discard_orphans(user_id)

      cond do
        path = ready(tenant_id, user_id) -> {:ok, {:ready, path}}
        take_failure(user_id) -> {:error, :export_failed}
        in_flight?(user_id) -> {:ok, :pending}
        true -> enqueue(tenant_id, user_id)
      end
    end
  end

  def request(_), do: {:error, :forbidden}

  @doc "Removes every archive built for a tenant."
  def discard(tenant_id) do
    dir() |> Path.join("#{tenant_id}.*.zip") |> Path.wildcard() |> Enum.each(&File.rm_rf!/1)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"sweep" => true}}) do
    with {:ok, names} <- File.ls(dir()) do
      for name <- names, path = Path.join(dir(), name), expired?(path), do: File.rm_rf(path)
    end

    :ok
  end

  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id, "user_id" => user_id}}) do
    scope = Scope.for_user(Repo.get(User, user_id))
    publish = &publish(&1, scope, archive_path(tenant_id, user_id))

    with %Scope{tenant_id: ^tenant_id} <- scope,
         :ok <- File.mkdir_p(dir()),
         :ok <- File.chmod(dir(), 0o700),
         :ok <- Export.with_archive(scope, publish, Clay.Storage.backend(), dir()) do
      :ok
    else
      reason -> {:cancel, failure(reason)}
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: @timeout

  # The per-user lock makes the in-flight check and the charge one step, so two
  # concurrent requests cannot both spend a tenant's hourly build.
  defp enqueue(tenant_id, user_id) do
    args = %{tenant_id: tenant_id, user_id: user_id}

    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["export:" <> user_id])

      with false <- in_flight?(user_id),
           :ok <- RateLimiter.check_account(:exports, tenant_id),
           {:ok, _job} <- Oban.insert(new(args, priority: recent_builds(tenant_id))) do
        {:ok, :pending}
      else
        true -> {:ok, :pending}
        error -> error
      end
    end)
  end

  defp publish(path, %Scope{tenant_id: tenant_id} = scope, destination) do
    with :ok <- Authz.authorize(scope, :read, {:tenant, tenant_id}),
         do: File.rename(path, destination)
  end

  defp ready(tenant_id, user_id) do
    path = archive_path(tenant_id, user_id)

    cond do
      not File.regular?(path) ->
        nil

      expired?(path) ->
        File.rm(path)
        nil

      true ->
        path
    end
  end

  defp expired?(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> System.os_time(:millisecond) - mtime * 1000 >= @ttl
      {:error, _} -> true
    end
  end

  # Oban records a crash or timeout as discarded and `{:cancel, _}` as
  # cancelled. Deleting the row is what makes the report happen once.
  defp take_failure(user_id) do
    since = DateTime.add(DateTime.utc_now(), -@ttl, :millisecond)

    {count, _} =
      Repo.delete_all(
        from(j in jobs(:user_id, user_id), where: j.state in @failed and j.attempted_at > ^since)
      )

    count > 0
  end

  # A deploy or crash mid-build leaves the row executing, and Oban has no
  # Lifeline here to rescue it. Oban kills a live build at its timeout, so an
  # older executing row is an orphan that would block this user's exports.
  defp discard_orphans(user_id) do
    now = DateTime.utc_now()
    stale = DateTime.add(now, -@orphaned_after, :millisecond)

    Repo.update_all(
      from(j in jobs(:user_id, user_id),
        where: j.state == "executing" and j.attempted_at < ^stale
      ),
      set: [state: "discarded", discarded_at: now]
    )
  end

  defp in_flight?(user_id),
    do: Repo.exists?(from(j in jobs(:user_id, user_id), where: j.state in @in_flight))

  # Oban runs lower priorities first, so repeats wait behind other tenants.
  defp recent_builds(tenant_id) do
    since = DateTime.add(DateTime.utc_now(), -@ttl, :millisecond)
    query = from(j in jobs(:tenant_id, tenant_id), where: j.inserted_at > ^since)
    min(Repo.aggregate(query, :count), 9)
  end

  defp jobs(key, value) do
    worker = inspect(__MODULE__)

    from(j in Oban.Job,
      where: j.worker == ^worker and fragment("?->>? = ?", j.args, ^Atom.to_string(key), ^value)
    )
  end

  defp failure({:error, reason}) when is_atom(reason), do: reason
  defp failure(_), do: :export_failed

  defp archive_path(tenant_id, user_id), do: Path.join(dir(), "#{tenant_id}.#{user_id}.zip")

  defp dir do
    Application.get_env(:clay, :export_dir) || Path.join(System.tmp_dir!(), "clay-exports")
  end
end
