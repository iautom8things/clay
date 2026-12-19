defmodule Clay.Sandbox.Launcher do
  @moduledoc "Admission, bootstrap and recovery for one bounded sandbox attempt per user."
  import Ecto.Query
  alias Ecto.Changeset
  alias Clay.{Authz, Repo, Sandbox, Sessions, Usage}
  alias Clay.Accounts.{Scope, User}
  alias Clay.Sandbox.{Attempt, Bootstrap, Worker}
  alias Clay.Usage.Account

  @lease_seconds div(to_timeout(hour: 1), 1000)
  @idle_seconds div(to_timeout(minute: 10), 1000)
  @reserved_seconds @lease_seconds + 180
  @dispatch_timeout to_timeout(second: 30)
  @dispatch_persistence_timeout to_timeout(second: 5)

  def speculative(scope, project), do: admit(scope, project, :design, true)
  def design(scope, project), do: admit(scope, project, :design, false)
  def export(scope, project), do: admit(scope, project, :export, false)

  defp admit(%Scope{} = scope, project, kind, speculative?) do
    with :ok <- Authz.authorize(scope, :write, project),
         {:ok, config} <- Sandbox.configured(),
         {:ok, profile} <- profile(config, kind),
         {:ok, secret} <- Bootstrap.issue() do
      Repo.transaction(fn ->
        Clay.KillSwitch.admit!()
        user = Repo.one!(from u in User, where: u.id == ^scope.user.id, lock: "FOR UPDATE")

        if Authz.authorize(Scope.for_user(user), :write, project) != :ok,
          do: Repo.rollback(:forbidden)

        now = DateTime.utc_now()
        account = Repo.get(Account, user.tenant_id)
        eligible!(account, speculative?, now)
        trial_project!(account, project)

        existing =
          Repo.one(from a in Attempt, where: a.user_id == ^user.id and is_nil(a.terminal_at))

        speculated_at =
          Repo.one(
            from a in Attempt,
              where: a.user_id == ^user.id and a.speculative,
              select: max(a.inserted_at)
          )

        cond do
          existing && existing.project_id == project.id && existing.kind == kind ->
            existing

          existing ->
            Repo.rollback(:session_inflight)

          speculative? && speculated_at &&
              DateTime.diff(now, speculated_at) < @idle_seconds ->
            Repo.rollback(:speculative_debounce)

          true ->
            identity = %{
              id: Ecto.UUID.generate(),
              session_id: Ecto.UUID.generate(),
              lease_expires_at: DateTime.add(now, @lease_seconds) |> DateTime.truncate(:second)
            }

            request =
              case Sandbox.adapter(config.adapter).prepare(config, profile, identity) do
                {:ok, request} -> request
                {:error, reason} -> Repo.rollback(reason)
              end

            reservation = Ecto.UUID.generate()

            case Usage.reserve(
                   user.tenant_id,
                   identity.session_id,
                   reservation,
                   compute_credits(@reserved_seconds),
                   sandbox_seconds: @reserved_seconds
                 ) do
              {:ok, _} -> :ok
              {:error, reason} -> Repo.rollback(reason)
            end

            attempt =
              Repo.insert!(%Attempt{
                id: identity.id,
                session_id: identity.session_id,
                reservation_id: reservation,
                user_id: user.id,
                tenant_id: user.tenant_id,
                project_id: project.id,
                kind: kind,
                speculative: speculative?,
                adapter: config.adapter,
                image_digest: profile.image_digest,
                request: request,
                bootstrap_hash: secret.hash,
                bootstrap_ciphertext: secret.ciphertext,
                state: :admitted,
                lease_expires_at: identity.lease_expires_at,
                last_activity_at: now
              })

            enqueue!(attempt.id)
            attempt
        end
      end)
    end
  end

  defp admit(_, _, _, _), do: {:error, :forbidden}

  defp profile(config, kind) do
    case config.profiles[kind] do
      %{image: image, image_digest: digest} = profile
      when is_binary(image) and is_binary(digest) ->
        if Regex.match?(~r/^sha256:[0-9a-f]{64}$/, digest) and
             String.ends_with?(image, "@" <> digest),
           do: {:ok, profile},
           else: {:error, :unpinned_image}

      _ ->
        {:error, :profile_unconfigured}
    end
  end

  defp eligible!(nil, _, _), do: Repo.rollback(:account_not_found)
  defp eligible!(%Account{plan: :free}, _, _), do: Repo.rollback(:free_account)

  defp eligible!(account, speculative?, now) do
    if account.concurrency_limit < 1 or account.sandbox_limit_seconds < 1 or
         (account.plan != :credits and DateTime.compare(account.period_end, now) != :gt),
       do: Repo.rollback(:read_only)

    if speculative? and account.plan == :trial, do: Repo.rollback(:paid_account_required)
  end

  # A trial's credits are for its first AI project; the account's project_limit
  # of 1 refuses any other with :project_cap.
  defp trial_project!(%Account{plan: :trial} = account, project) do
    case Usage.put_resource(account.tenant_id, :project, project.id, 1) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp trial_project!(_account, _project), do: :ok

  @doc "Trusted recovery entrypoint. A missing observation never proves a task stopped."
  def reconcile(id, now \\ DateTime.utc_now()) do
    now = %{now | microsecond: {elem(now.microsecond, 0), 6}}

    with {:ok, config} <- Sandbox.configured(),
         {:ok, attempt} <- prepare_reconcile(id, now),
         true <- attempt.adapter == config.adapter do
      if attempt.terminal_at do
        {:ok, attempt}
      else
        adapter = Sandbox.adapter(attempt.adapter)

        # Stop known tasks even when discovery is unavailable.
        stop_known(adapter, config, attempt)

        with {:ok, tasks} <- adapter.observe(config, attempt.request, attempt.task_ids),
             {:ok, attempt} <- reconcile_tasks(config, adapter, attempt, tasks, now) do
          open_session(attempt)
        end
      end
    else
      false -> {:error, :adapter_changed}
      error -> error
    end
  end

  defp prepare_reconcile(id, now) do
    locked(id, fn attempt ->
      cond do
        attempt.terminal_at ->
          attempt

        attempt.stop_requested_at ->
          if is_nil(attempt.launched_at) and attempt.task_ids == [],
            do: request_stop!(attempt, attempt.stop_requested_at),
            else: attempt

        DateTime.compare(now, attempt.lease_expires_at) != :lt or
            DateTime.diff(now, last_activity(attempt)) >= @idle_seconds ->
          request_stop!(attempt, now)

        true ->
          attempt
      end
    end)
  end

  defp last_activity(attempt) do
    session_id = Ecto.UUID.dump!(attempt.session_id)

    timestamps =
      for table <- ["worker_commands", "worker_events"] do
        Repo.one(
          from row in table,
            where: row.session_id == ^session_id,
            select: type(max(row.inserted_at), :utc_datetime_usec)
        )
      end

    [attempt.last_activity_at | timestamps] |> Enum.reject(&is_nil/1) |> Enum.max(DateTime)
  end

  defp reconcile_tasks(config, adapter, attempt, tasks, now) do
    with {:ok, attempt} <- remember(attempt.id, tasks) do
      cond do
        attempt.stop_requested_at ->
          stop_result = stop_known(adapter, config, attempt)

          with {:ok, observed} <- adapter.observe(config, attempt.request, attempt.task_ids),
               {:ok, current} <- record_observation(attempt.id, observed, now) do
            if current.terminal_at || stop_result == :ok, do: {:ok, current}, else: stop_result
          end

        tasks == [] and attempt.state in [:admitted, :launch_unknown] ->
          launch(config, adapter, attempt.id)

        Enum.any?(tasks, &(&1.status == "CREATED")) ->
          launch(config, adapter, attempt.id)

        true ->
          record_observation(attempt.id, tasks, now)
      end
    end
  end

  defp launch(config, adapter, id) do
    with {:ok, attempt} <-
           locked(id, fn attempt ->
             now = DateTime.utc_now()

             cond do
               attempt.terminal_at || attempt.stop_requested_at ->
                 attempt

               DateTime.compare(now, attempt.lease_expires_at) != :lt ->
                 request_stop!(attempt, now)

               true ->
                 update!(attempt, state: :launch_unknown, launched_at: attempt.launched_at || now)
             end
           end) do
      if attempt.stop_requested_at || attempt.terminal_at do
        {:ok, attempt}
      else
        with {:ok, bootstrap} <- Bootstrap.decrypt(attempt.bootstrap_ciphertext),
             {:ok, current} <- prepare_reconcile(id, DateTime.utc_now()),
             {:ok, {tasks, attempt}} <- dispatch(adapter, config, current, bootstrap),
             :ok <- stop_known(adapter, config, attempt) do
          record_observation(id, tasks, DateTime.utc_now())
        end
      end
    end
  end

  defp dispatch(adapter, config, attempt, bootstrap) do
    timeout = Map.get(config, :dispatch_timeout, @dispatch_timeout)
    deadline = System.monotonic_time(:millisecond) + timeout

    Repo.transaction(
      fn ->
        Clay.KillSwitch.admit!()

        if attempt.stop_requested_at || attempt.terminal_at do
          {[], attempt}
        else
          with {:ok, tasks} <- start_bounded(adapter, config, attempt, bootstrap, deadline),
               {:ok, attempt} <- remember(attempt.id, tasks) do
            {tasks, attempt}
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end
      end,
      timeout: timeout + @dispatch_persistence_timeout,
      deadline: deadline + @dispatch_persistence_timeout
    )
  end

  defp start_bounded(adapter, config, attempt, bootstrap, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      task = Task.async(fn -> adapter.start(config, attempt.request, bootstrap) end)

      case Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        nil -> {:error, :dispatch_timeout}
      end
    else
      {:error, :dispatch_timeout}
    end
  end

  defp remember(id, tasks) do
    locked(id, fn attempt ->
      ids = Enum.uniq(attempt.task_ids ++ Enum.map(tasks, & &1.id))
      if ids == attempt.task_ids, do: attempt, else: update!(attempt, task_ids: ids)
    end)
  end

  defp stop_known(_adapter, _config, %{stop_requested_at: nil}), do: :ok

  defp stop_known(adapter, config, attempt) do
    results = Enum.map(attempt.task_ids, &adapter.stop(config, attempt.request, &1))
    Enum.find(results, :ok, &(&1 != :ok))
  end

  defp record_observation(id, tasks, now) do
    locked(id, fn attempt ->
      observed = Map.new(tasks, &{&1.id, &1.status})

      stopped? =
        attempt.task_ids != [] and Enum.all?(attempt.task_ids, &(observed[&1] == "STOPPED"))

      cond do
        attempt.terminal_at ->
          attempt

        stopped? ->
          revoke(attempt, :stopped)

          observations =
            Map.new(tasks, fn task ->
              {task.id, Map.take(task, [:created_at, :stopped_at, :status])}
            end)

          Repo.insert_all("sandbox_terminals", [
            %{
              attempt_id: Ecto.UUID.dump!(id),
              task_ids: attempt.task_ids,
              observed_at: now,
              observations: observations
            }
          ])

          update!(attempt, state: :stopped, terminal_at: now)

        attempt.stop_requested_at ->
          attempt

        tasks != [] and attempt.state != :running ->
          update!(attempt, state: :running)

        true ->
          attempt
      end
    end)
  end

  @doc "Settles sandbox time only from retained adapter timestamps, never worker claims."
  def settle_compute(id) do
    locked(id, fn attempt ->
      if is_nil(attempt.terminal_at), do: Repo.rollback(:not_terminal)

      if attempt.state == :cancelled,
        do: close_if_settled!(attempt),
        else: settle_stopped!(attempt)
    end)
  end

  defp settle_stopped!(attempt) do
    observations =
      Repo.one!(
        from t in "sandbox_terminals",
          where: t.attempt_id == ^Ecto.UUID.dump!(attempt.id),
          select: t.observations
      )

    seconds =
      Enum.reduce(observations, 0, fn {_id, task}, total ->
        start = task["created_at"]
        finish = task["stopped_at"]

        if not is_integer(start) or not is_integer(finish) or finish < start,
          do: Repo.rollback(:compute_time_unavailable)

        total + max(60, div(finish - start + 999_999, 1_000_000))
      end)

    cost = compute_credits(seconds)

    case Usage.settle(attempt.tenant_id, attempt.reservation_id, cost, sandbox_seconds: seconds) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    close_if_settled!(attempt)
  end

  defp compute_credits(seconds) do
    Decimal.new("0.09874")
    |> Decimal.mult(seconds)
    |> Decimal.div(3600)
    |> Usage.credits_for_cost()
  end

  defp close_if_settled!(attempt) do
    pending? =
      Repo.exists?(
        from r in "usage_reservations",
          where: r.session_id == ^Ecto.UUID.dump!(attempt.session_id) and r.state == "reserved"
      )

    if pending? do
      :reservations_pending
    else
      case Usage.close_session(attempt.tenant_id, attempt.session_id) do
        {:ok, _} -> :settled
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  defp request_stop!(attempt, now) do
    revoke(attempt)

    if is_nil(attempt.launched_at) and attempt.task_ids == [] do
      case Usage.release(attempt.tenant_id, attempt.reservation_id) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end

      close_if_settled!(attempt)
      update!(attempt, state: :cancelled, stop_requested_at: now, terminal_at: now)
    else
      update!(attempt, state: :stopping, stop_requested_at: now)
    end
  end

  @doc "Persists stop intent before making any external stop request."
  def stop(id) do
    locked(id, fn attempt ->
      if attempt.terminal_at || attempt.stop_requested_at do
        attempt
      else
        updated = request_stop!(attempt, DateTime.utc_now())
        if is_nil(updated.terminal_at), do: enqueue!(id)
        updated
      end
    end)
  end

  @doc "Updates activity without extending the absolute lease or reviving stop intent."
  def activity(id) do
    locked(id, fn attempt ->
      now = DateTime.utc_now()

      if attempt.stop_requested_at || attempt.terminal_at ||
           DateTime.compare(now, attempt.lease_expires_at) != :lt,
         do: Repo.rollback(:inactive_session)

      update!(attempt, last_activity_at: now)
    end)
  end

  # Once its one task is known, the attempt's session opens without a source
  # IP and takes the task's bootstrap token, which the gateway's
  # `consume_bootstrap` binds to the worker's real address.
  # The payer is read before the transaction
  # (KMS for a connected key), so a slow key service never holds the
  # kill-switch share lock or the attempt row; a key changed meanwhile makes
  # it stale, and it is read again. With admission closed it never opens: the
  # kill switch stops the task. Nor does it once the attempt is stopping or
  # ended, so no row opens after its revoke ran.
  defp open_session(
         %Attempt{
           task_ids: [_task],
           bootstrap_consumed_at: nil,
           stop_requested_at: nil,
           terminal_at: nil
         } = attempt
       ),
       do: open_session(attempt, 3)

  defp open_session(attempt), do: {:ok, attempt}

  defp open_session(attempt, tries) do
    with {:ok, payer} <- Clay.Byo.session_payer(attempt.tenant_id, attempt.session_id) do
      case Repo.transaction(fn -> open!(attempt, payer) end) do
        {:error, :byo_changed} when tries > 1 -> open_session(attempt, tries - 1)
        {:error, :byo_changed} -> {:error, :byo_unavailable}
        {:error, :admission_disabled} -> {:ok, Repo.get!(Attempt, attempt.id)}
        result -> result
      end
    end
  end

  defp open!(%Attempt{id: id, tenant_id: tenant_id}, payer) do
    Clay.KillSwitch.admit!()
    {%{credential_version: version}, payer} = Map.split(payer, [:credential_version])
    unless Clay.Byo.current?(tenant_id, version), do: Repo.rollback(:byo_changed)
    attempt = Repo.one!(from a in Attempt, where: a.id == ^id, lock: "FOR UPDATE")

    case attempt do
      %Attempt{
        task_ids: [task_id],
        bootstrap_consumed_at: nil,
        stop_requested_at: nil,
        terminal_at: nil
      } ->
        if DateTime.compare(attempt.lease_expires_at, DateTime.utc_now()) != :gt,
          do: Repo.rollback(:inactive_session)

        attrs = %{
          id: attempt.session_id,
          tenant_id: attempt.tenant_id,
          project_id: attempt.project_id,
          reservation_id: attempt.reservation_id,
          attempt_token: attempt.id,
          task_arn: task_id,
          image_digest: attempt.image_digest,
          tool_profile: Atom.to_string(attempt.kind),
          lease_expires_at: attempt.lease_expires_at
        }

        with {:ok, session} <- Sessions.create(Map.merge(attrs, payer)) do
          Repo.query!(
            """
            UPDATE sessions SET bootstrap_token_hash = $2,
              bootstrap_expires_at = LEAST(lease_expires_at,
                date_trunc('second', clock_timestamp() AT TIME ZONE 'UTC') + interval '5 minutes')
            WHERE id = $1
            """,
            [Ecto.UUID.dump!(session.id), attempt.bootstrap_hash],
            log: false
          )

          update!(attempt, bootstrap_consumed_at: DateTime.utc_now())
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      # Opened already, or stopping: nothing to open.
      attempt ->
        attempt
    end
  end

  @doc """
  The gateway's bootstrap exchange (`Clay.Sessions.Bootstrap.exchange/2`), run
  on control for trusted tools: consumes the token of a session the launcher
  opened, binds `source_ip` and mints the capability.
  """
  def exchange(token, source_ip) when is_binary(token) and byte_size(token) <= 256 do
    Repo.transaction(fn ->
      Clay.KillSwitch.admit!()

      with {:ok, ip} <- Clay.Sessions.Session.normalize_ip(source_ip),
           %{rows: [[%{"session_id" => id}]]} <-
             Repo.query!(
               "SELECT public.consume_bootstrap($1, $2)",
               [Bootstrap.hash(token), ip],
               log: false
             ),
           {:ok, capability} <- Sessions.mint(id) do
        %{session_id: id, capability: capability}
      else
        _ -> Repo.rollback(:invalid_bootstrap)
      end
    end)
  end

  def exchange(_, _), do: {:error, :invalid_bootstrap}

  @doc "Requeues unresolved attempts and active ledger admissions after control-plane restart."
  def recover do
    Repo.all(
      from a in Attempt,
        join: r in "usage_reservations",
        on: r.id == a.reservation_id,
        join: s in "usage_sessions",
        on: s.id == a.session_id,
        where: is_nil(a.terminal_at) or r.state == "reserved" or s.active,
        select: a.id
    )
    |> Enum.each(&enqueue!/1)

    :ok
  end

  defp revoke(attempt, state \\ :inactive) do
    if Repo.get(Clay.Sessions.Session, attempt.session_id) do
      case Sessions.set_state(attempt.session_id, state) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  defp locked(id, fun) do
    Repo.transaction(fn ->
      case Repo.one(from a in Attempt, where: a.id == ^id, lock: "FOR UPDATE") do
        nil -> Repo.rollback(:attempt_not_found)
        attempt -> fun.(attempt)
      end
    end)
  end

  defp update!(attempt, attrs), do: attempt |> Changeset.change(attrs) |> Repo.update!()
  defp enqueue!(id), do: %{"attempt_id" => id} |> Worker.new() |> Oban.insert!()
end
