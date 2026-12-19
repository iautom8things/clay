defmodule Clay.Storage.Checkpoints do
  @moduledoc "Authorized checkpoint access, Postgres writer leases and version compare-and-set."
  import Ecto.Query
  alias Clay.{Authz, Repo, Storage, Usage}
  alias Clay.Projects.Record
  alias Clay.Storage.{Checkpoint, Retention}

  @max_bytes 300_000_000
  @lease_timeout to_timeout(minute: 60)

  def max_bytes, do: @max_bytes

  def current(actor, project) do
    with :ok <- Authz.authorize(actor, :read, project) do
      record = Repo.get!(Record, project.id)
      {:ok, %{version: record.storage_version, sha256: record.checkpoint_sha256}}
    end
  end

  @doc """
  Grants `session_id` the project's writer lease. A session that already holds
  a live lease gets it back, so a retry after a crash works. A live lease held
  by a hosted session that is no longer active is replaced; any other live
  lease is a `:writer_conflict`.
  """
  def acquire(actor, project, session_id) do
    with :ok <- Authz.authorize(actor, :write, project),
         {:ok, session_id} <- Ecto.UUID.cast(session_id),
         :ok <- session_actor(actor, session_id) do
      locked(project, fn record ->
        cond do
          live_lease?(record) and record.storage_lease_session_id == session_id ->
            {:ok, lease_of(record)}

          live_lease?(record) and holder_active?(record) ->
            {:error, :writer_conflict}

          true ->
            expires = DateTime.add(database_now(record), @lease_timeout, :millisecond)

            record
            |> Ecto.Changeset.change(
              storage_lease_token: Ecto.UUID.generate(),
              storage_lease_session_id: session_id,
              storage_lease_expires_at: expires
            )
            |> Repo.update!()
            |> then(&{:ok, lease_of(&1)})
        end
      end)
    else
      :error -> {:error, :invalid_session}
      error -> error
    end
  end

  defp lease_of(record) do
    %{
      token: record.storage_lease_token,
      session_id: record.storage_lease_session_id,
      expires_at: record.storage_lease_expires_at,
      base_version: record.storage_version
    }
  end

  # A writer that isn't a hosted session keeps its lease until it expires.
  defp holder_active?(record) do
    Repo.one(
      from s in Clay.Sessions.Session,
        where: s.id == ^record.storage_lease_session_id,
        select:
          s.state == :active and
            fragment("? AT TIME ZONE 'UTC' > clock_timestamp()", s.lease_expires_at)
    ) != false
  end

  def release(actor, project, token) do
    with :ok <- Authz.authorize(actor, :write, project) do
      locked(project, fn record ->
        with :ok <- lease(record, actor, token) do
          record
          |> Ecto.Changeset.change(
            storage_lease_token: nil,
            storage_lease_session_id: nil,
            storage_lease_expires_at: nil
          )
          |> Repo.update!()

          {:ok, :released}
        end
      end)
    end
  end

  @doc "Issues an exact staging key. S3 verifies both the policy size ceiling and checksum."
  def presign_upload(actor, project, token, sha256, limit, backend \\ Storage.backend()) do
    with :ok <- Authz.authorize(actor, :write, project),
         :ok <- valid_claim(sha256, limit) do
      locked(project, fn record ->
        with :ok <- lease(record, actor, token),
             key = staging_key(record),
             {:ok, post} <- Storage.call(backend, :presign_post, [key, limit, sha256]) do
          {:ok, Map.merge(post, %{key: key, sha256: sha256, size: limit})}
        end
      end)
    end
  end

  def presign_download(actor, project, backend \\ Storage.backend()) do
    with :ok <- Authz.authorize(actor, :read, project),
         %{checkpoint_sha256: sha} when is_binary(sha) <- Repo.get!(Record, project.id) do
      Storage.call(backend, :presign_get, [checkpoint_key(project.id, sha)])
    else
      %Record{} -> {:error, :no_checkpoint}
      error -> error
    end
  end

  @doc "Local/worker upload path. Hosted control and gateway roles issue POST policies instead."
  def stage(actor, project, token, data, backend \\ Storage.backend()) do
    with :ok <- Clay.Uploads.worker_only(),
         :ok <- Authz.authorize(actor, :write, project),
         sha = Storage.sha256(data),
         :ok <- valid_claim(sha, byte_size(data)) do
      locked(project, fn record ->
        with :ok <- lease(record, actor, token),
             key = staging_key(record),
             :ok <- Storage.call(backend, :put, [key, data]) do
          {:ok, %{key: key, sha256: sha, size: byte_size(data)}}
        end
      end)
    end
  end

  @doc "HEADs and conditionally copies opaque bytes before changing the version pointer."
  def promote(actor, project, token, base_version, claim, backend \\ Storage.backend()) do
    metadata = %{
      tenant_id: project.tenant_id,
      project_id: project.id,
      session_id: if(match?(%Clay.Sessions.Session{}, actor), do: actor.id)
    }

    Clay.Observability.stage(:promotion, metadata, fn ->
      result = do_promote(actor, project, token, base_version, claim, backend)

      if match?({:error, _}, result),
        do: Clay.Observability.record(:failed_promotions, 1, metadata)

      result
    end)
  end

  defp do_promote(actor, project, token, base_version, claim, backend) do
    with :ok <- Authz.authorize(actor, :write, project),
         %{key: key, sha256: sha, size: size} <- claim,
         :ok <- valid_claim(sha, size) do
      locked(project, fn record ->
        with :ok <- lease(record, actor, token),
             :ok <- base(record, base_version),
             true <- staged_for?(record, key),
             {:ok, metadata} <- Storage.call(backend, :head, [key]),
             :ok <- verify(metadata, sha, size),
             :ok <- import_current(record, backend),
             checkpoints = history(record.id),
             :ok <-
               account_bytes(record, Retention.bytes([%{sha256: sha, size: size} | checkpoints])),
             destination = checkpoint_key(project.id, sha),
             :ok <- copy_new(backend, key, destination, metadata),
             {:ok, copied} <- Storage.call(backend, :head, [destination]),
             :ok <- verify(copied, sha, size),
             :ok <- lease(record, actor, token) do
          updated =
            record
            |> Ecto.Changeset.change(
              checkpoint_sha256: sha,
              storage_version: record.storage_version + 1
            )
            |> Repo.update!()

          Repo.insert!(%Checkpoint{
            project_id: record.id,
            version: updated.storage_version,
            sha256: sha,
            size: size,
            inserted_at: database_now(record)
          })

          {:ok, %{version: updated.storage_version, sha256: sha, key: destination}}
        else
          false -> {:error, :invalid_staging_key}
          error -> error
        end
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_claim}
    end
  end

  def checkpoint_key(project_id, sha), do: "checkpoints/#{project_id}/#{sha}"

  @doc "Trusted nightly maintenance. Shares the promotion lock and releases quota after deletion."
  def prune(project, backend \\ Storage.backend(), now \\ DateTime.utc_now()) do
    locked(project, fn record ->
      with :ok <- import_current(record, backend) do
        checkpoints = history(record.id)
        expired = Retention.expired(checkpoints, now)
        expired_ids = MapSet.new(expired, & &1.id)
        retained = Enum.reject(checkpoints, &MapSet.member?(expired_ids, &1.id))
        retained_shas = MapSet.new(retained, & &1.sha256)

        objects =
          expired
          |> Enum.uniq_by(& &1.sha256)
          |> Enum.reject(fn checkpoint ->
            checkpoint.sha256 == record.checkpoint_sha256 or
              MapSet.member?(retained_shas, checkpoint.sha256)
          end)

        with :ok <- delete_objects(record.id, objects, backend),
             :ok <- account_bytes(record, Retention.bytes(retained)) do
          ids = MapSet.to_list(expired_ids)
          Repo.delete_all(from c in Checkpoint, where: c.id in ^ids)
          {:ok, %{versions: length(expired), objects: length(objects)}}
        end
      end
    end)
  end

  defp history(project_id),
    do: Repo.all(from c in Checkpoint, where: c.project_id == ^project_id)

  defp import_current(%{checkpoint_sha256: nil}, _backend), do: :ok

  defp import_current(record, backend) do
    if Repo.exists?(
         from c in Checkpoint,
           where: c.project_id == ^record.id and c.version == ^record.storage_version
       ) do
      :ok
    else
      with {:ok, metadata} <-
             Storage.call(backend, :head, [checkpoint_key(record.id, record.checkpoint_sha256)]) do
        Repo.insert!(%Checkpoint{
          project_id: record.id,
          version: record.storage_version,
          sha256: record.checkpoint_sha256,
          size: metadata.size,
          inserted_at: %{record.updated_at | microsecond: {0, 6}}
        })

        :ok
      end
    end
  end

  defp account_bytes(record, bytes) do
    case Usage.put_resource(record.tenant_id, :retained_bytes, "checkpoints/#{record.id}", bytes) do
      {:ok, _} -> :ok
      {:error, :account_not_found} = error -> if Clay.Hosted.enabled?(), do: error, else: :ok
      error -> error
    end
  end

  defp copy_new(backend, source, destination, metadata) do
    case Storage.call(backend, :head, [destination]) do
      {:ok, copied} ->
        verify(copied, metadata.sha256, metadata.size)

      {:error, reason} when reason in [:not_found, :enoent] ->
        Storage.call(backend, :copy, [source, destination, metadata])

      error ->
        error
    end
  end

  defp delete_objects(project_id, objects, backend) do
    Enum.reduce_while(objects, :ok, fn checkpoint, :ok ->
      case Storage.call(backend, :delete, [checkpoint_key(project_id, checkpoint.sha256)]) do
        :ok -> {:cont, :ok}
        {:error, :not_found} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp locked(project, fun) do
    Repo.transact(fn ->
      record = Repo.one!(from p in Record, where: p.id == ^project.id, lock: "FOR UPDATE")
      fun.(record)
    end)
  end

  defp live_lease?(%{storage_lease_expires_at: nil}), do: false

  defp live_lease?(record),
    do: DateTime.compare(record.storage_lease_expires_at, database_now(record)) == :gt

  defp database_now(record) do
    Repo.one!(
      from p in Record,
        where: p.id == ^record.id,
        select: type(fragment("(clock_timestamp() AT TIME ZONE 'UTC')"), :utc_datetime_usec)
    )
  end

  defp lease(record, actor, token) do
    if live_lease?(record) and record.storage_lease_token == token,
      do: session_actor(actor, record.storage_lease_session_id),
      else: {:error, :writer_conflict}
  end

  defp session_actor(%Clay.Sessions.Session{id: id}, id), do: :ok
  defp session_actor(%Clay.Sessions.Session{}, _), do: {:error, :forbidden}
  defp session_actor(_actor, _id), do: :ok

  defp base(%{storage_version: version}, version), do: :ok
  defp base(_record, _version), do: {:error, :stale_version}

  defp valid_claim(sha, size)
       when is_binary(sha) and is_integer(size) and size > 0 and size <= @max_bytes do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, sha), do: :ok, else: {:error, :invalid_claim}
  end

  defp valid_claim(_sha, _size), do: {:error, :invalid_claim}

  defp staging_key(record),
    do:
      "staging/#{record.storage_lease_session_id}/#{record.id}/#{record.storage_lease_token}/#{Ecto.UUID.generate()}"

  defp staged_for?(record, key) do
    prefix =
      "staging/#{record.storage_lease_session_id}/#{record.id}/#{record.storage_lease_token}/"

    Storage.valid_key?(key) and String.starts_with?(key, prefix) and
      not String.contains?(String.replace_prefix(key, prefix, ""), "/")
  end

  defp verify(%{size: size, sha256: sha}, sha, size), do: :ok
  defp verify(_metadata, _sha, _size), do: {:error, :object_mismatch}
end
