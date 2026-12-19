defmodule Clay.Retention do
  @moduledoc "Account erasure and restricted legal holds on chat and screening evidence."
  import Ecto.Query
  alias Clay.{Authz, Repo, Storage}
  alias Clay.Accounts.{Scope, Tenant, User, UserToken}
  alias Clay.Projects.Record
  alias Clay.Retention.{Data, DeletionJob, Files}

  @drain_timeout to_timeout(minute: 65)
  @hold_types %{
    chat: Clay.Chat.Event,
    private_chat: Clay.Chat.PrivateEntry,
    screening: Clay.Screening.Decision
  }

  def request_deletion(%Scope{user: %User{} = user, tenant_id: tenant_id})
      when tenant_id == user.tenant_id do
    result =
      Repo.transact(fn ->
        with %User{} <-
               Repo.one(
                 from(u in User,
                   where: u.id == ^user.id and u.tenant_id == ^tenant_id,
                   lock: "FOR UPDATE"
                 )
               ),
             %Tenant{} = tenant <-
               Repo.one(from(t in Tenant, where: t.id == ^tenant_id, lock: "FOR UPDATE")) do
          if tenant.deletion_requested_at do
            {:ok, {tenant, []}}
          else
            now = DateTime.utc_now()

            {:ok, _} = Clay.Byo.forget(tenant_id)
            attempts = Repo.all(from(a in Clay.Sandbox.Attempt, where: a.tenant_id == ^tenant_id))

            for attempt <- attempts, is_nil(attempt.terminal_at) do
              case Clay.Sandbox.Launcher.stop(attempt.id) do
                {:ok, _} -> :ok
                {:error, reason} -> Repo.rollback(reason)
              end
            end

            latest_lease =
              Repo.one(
                from(s in Clay.Sessions.Session,
                  where: s.tenant_id == ^tenant_id,
                  select: max(s.lease_expires_at)
                )
              )

            latest_lease =
              [latest_lease | Enum.map(attempts, & &1.lease_expires_at)]
              |> Enum.reject(&is_nil/1)
              |> Enum.max(DateTime, fn -> nil end)

            purge_after = DateTime.add(now, @drain_timeout, :millisecond)

            latest_lease =
              if latest_lease, do: DateTime.add(latest_lease, to_timeout(minute: 5), :millisecond)

            purge_after =
              if latest_lease && DateTime.compare(latest_lease, purge_after) == :gt,
                do: latest_lease,
                else: purge_after

            tenant =
              tenant
              |> Ecto.Changeset.change(deletion_requested_at: now, purge_after: purge_after)
              |> Repo.update!()

            tokens = Repo.all(from(t in UserToken, where: t.user_id == ^user.id))
            Repo.delete_all(from(t in UserToken, where: t.user_id == ^user.id))
            Repo.update_all(Data.tenant_query("sessions", tenant_id), set: [state: "inactive"])
            Repo.update_all(Data.tenant_query("usage_sessions", tenant_id), set: [active: false])
            Oban.insert!(DeletionJob.new(%{tenant_id: tenant_id}, scheduled_at: purge_after))
            {:ok, {tenant, tokens}}
          end
        else
          _ -> {:error, :forbidden}
        end
      end)

    case result do
      {:ok, {tenant, tokens}} ->
        Clay.Authz.broadcast_revoked(tenant.id)
        ClayWeb.UserAuth.disconnect_sessions(tokens)
        stop_local_work(tenant.id)
        {:ok, %{tenant_id: tenant.id, purge_after: tenant.purge_after}}

      error ->
        error
    end
  end

  def request_deletion(_), do: {:error, :forbidden}

  @doc "Retries the entire purge. Rows remain until every storage backend and directory succeeds."
  def purge(tenant_id, backends \\ storage_backends()) do
    Repo.transact(
      fn ->
        case Repo.one(from(t in Tenant, where: t.id == ^tenant_id, lock: "FOR UPDATE")) do
          nil ->
            {:ok, :deleted}

          %Tenant{deletion_requested_at: nil} ->
            {:error, :deletion_not_requested}

          tenant ->
            if DateTime.compare(tenant.purge_after, DateTime.utc_now()) == :gt do
              {:ok, {:pending, tenant.purge_after}}
            else
              projects =
                Repo.all(from(p in Record, where: p.tenant_id == ^tenant_id, lock: "FOR UPDATE"))

              with :ok <- purge_objects(projects, backends),
                   :ok <- purge_directories(projects),
                   :ok <- Clay.Retention.ExportJob.discard(tenant_id),
                   :ok <- Data.purge(tenant_id, Enum.map(projects, & &1.id)) do
                {:ok, :deleted}
              end
            end
        end
      end,
      timeout: to_timeout(minute: 30)
    )
  end

  @doc "Places a hold on one record. Only a current admin can preserve evidence."
  def hold(actor, type, id, reason) when is_binary(reason) and byte_size(reason) > 0 do
    change_hold(actor, type, id, true, reason)
  end

  def hold(_, _, _, _), do: {:error, :invalid_hold}

  @doc "Releasing evidence after erasure deletes it; live project evidence resumes normal retention."
  def release_hold(actor, type, id), do: change_hold(actor, type, id, false, nil)

  def storage_backends do
    case Application.get_env(:clay, :upload_s3) do
      nil -> [Storage.backend()]
      config -> Enum.uniq([Storage.backend(), {Storage.S3, config}])
    end
  end

  defp change_hold(%Scope{user: %User{id: user_id}}, type, id, held?, reason) do
    Repo.transact(fn ->
      with %User{role: :admin} = admin <- Repo.get(User, user_id),
           :ok <- Authz.authorize(admin, :read, {:tenant, admin.tenant_id}),
           {:ok, schema} <- Map.fetch(@hold_types, type),
           record when not is_nil(record) <- Repo.get(schema, id) do
        project_id = if type == :chat, do: record.project_id, else: record.project_slug

        if project = Repo.get(Record, project_id),
          do: Repo.one(from(t in Tenant, where: t.id == ^project.tenant_id, lock: "FOR UPDATE"))

        project = Repo.get(Record, project_id)

        record = Repo.one(from(r in schema, where: r.id == ^id, lock: "FOR UPDATE"), log: false)

        if is_nil(record) or (held? and (is_nil(project) or Map.get(record, :draft, false))),
          do: Repo.rollback(:invalid_hold)

        if not held? and is_nil(project) do
          Repo.delete!(record, log: false)
        else
          record
          |> Ecto.Changeset.change(legal_hold: held?, hold_reason: reason)
          |> Repo.update!(log: false)
        end

        {:ok, :updated}
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  defp change_hold(_, _, _, _, _), do: {:error, :forbidden}

  defp purge_objects(projects, backends) do
    for project <- projects, backend <- backends, reduce: :ok do
      :ok -> Storage.call(backend, :purge_project, [project.id])
      error -> error
    end
  end

  defp purge_directories(projects) do
    Enum.reduce_while(projects, :ok, fn project, :ok ->
      case Files.remove(project.dir) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp stop_local_work(tenant_id) do
    ids = Repo.all(from(p in Record, where: p.tenant_id == ^tenant_id, select: p.id))

    for id <- ids,
        {pid, _} <- Registry.lookup(Clay.AgentRegistry, id),
        do: DynamicSupervisor.terminate_child(Clay.AgentSup, pid)

    jobs = Repo.all(from(j in Clay.Jobs.Record, where: j.project_id in ^ids))
    for job <- jobs, not is_nil(job.oban_id), do: Oban.cancel_job(job.oban_id)
    :ok
  end
end
