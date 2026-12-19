defmodule Clay.Storage.PruneWorkerTest do
  # shared: application config project_storage is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  @moduletag :integration
  use Oban.Testing, repo: Clay.Repo
  import Clay.StorageFixtures
  alias Clay.{Storage, Usage}
  alias Clay.Projects.Record
  alias Clay.Storage.{Checkpoint, Checkpoints, PruneWorker, S3}
  @moduletag :minio
  @moduletag :tmp_dir

  test "failed tenants retry independently while a healthy tenant prunes and releases quota", %{
    tmp_dir: directory
  } do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    previous = Application.fetch_env(:clay, :project_storage)
    Application.put_env(:clay, :project_storage, {S3, config})

    on_exit(fn ->
      case previous do
        {:ok, backend} -> Application.put_env(:clay, :project_storage, backend)
        :error -> Application.delete_env(:clay, :project_storage)
      end

      delete_bucket(config)
    end)

    now = DateTime.utc_now()
    {capped_actor, capped_project} = project_fixture(Path.join(directory, "capped"))
    {:ok, capped_account} = account(capped_actor, now)
    capped_account |> Ecto.Changeset.change(storage_limit_bytes: 5) |> Repo.update!()
    legacy_key = legacy_pointer(capped_project, "legacy")
    assert :ok = S3.put(config, legacy_key, "legacy")

    {missing_actor, missing_project} = project_fixture(Path.join(directory, "missing"))
    {:ok, _} = account(missing_actor, now)
    missing_key = legacy_pointer(missing_project, "absent")

    {healthy_actor, healthy_project} = project_fixture(Path.join(directory, "healthy"))
    {:ok, _} = account(healthy_actor, now)
    {:ok, lease} = Checkpoints.acquire(healthy_actor, healthy_project, Ecto.UUID.generate())

    for version <- 1..22 do
      data = String.pad_leading(Integer.to_string(version), 2, "0")
      {:ok, claim} = Checkpoints.stage(healthy_actor, healthy_project, lease.token, data)

      assert {:ok, %{version: ^version}} =
               Checkpoints.promote(
                 healthy_actor,
                 healthy_project,
                 lease.token,
                 version - 1,
                 claim
               )
    end

    Repo.update_all(
      from(c in Checkpoint, where: c.project_id == ^healthy_project.id),
      set: [inserted_at: DateTime.add(now, -40, :day)]
    )

    assert charged(healthy_project) == 44
    assert :ok = perform_job(PruneWorker, %{})

    for project <- [capped_project, missing_project, healthy_project] do
      assert_enqueued(worker: PruneWorker, args: %{project_id: project.id})
    end

    assert %{success: 1, failure: 2} = Oban.drain_queue(queue: :default)
    refute_enqueued(worker: PruneWorker, args: %{project_id: healthy_project.id})
    assert charged(healthy_project) == 40

    assert Repo.aggregate(
             from(c in Checkpoint, where: c.project_id == ^healthy_project.id),
             :count
           ) == 20

    for data <- ["01", "02"] do
      assert {:error, :not_found} =
               S3.head(
                 config,
                 Checkpoints.checkpoint_key(healthy_project.id, Storage.sha256(data))
               )
    end

    assert {:ok, "22"} =
             S3.get(config, Checkpoints.checkpoint_key(healthy_project.id, Storage.sha256("22")))

    assert %{success: 0, failure: 2} =
             Oban.drain_queue(queue: :default, with_scheduled: true)

    refute_enqueued(worker: PruneWorker, args: %{project_id: healthy_project.id})
    assert charged(healthy_project) == 40

    capped_account |> Ecto.Changeset.change(storage_limit_bytes: 6) |> Repo.update!()
    assert :ok = S3.put(config, missing_key, "absent")
    assert %{success: 2, failure: 0} = Oban.drain_queue(queue: :default, with_scheduled: true)
    assert charged(capped_project) == 6
    assert charged(missing_project) == 6
    refute_enqueued(worker: PruneWorker)
  end

  defp account(actor, now),
    do: Usage.configure_account(actor.tenant_id, :pro, now, DateTime.add(now, 30, :day))

  defp legacy_pointer(project, data) do
    sha = Storage.sha256(data)

    Repo.get!(Record, project.id)
    |> Ecto.Changeset.change(checkpoint_sha256: sha, storage_version: 1)
    |> Repo.update!()

    Checkpoints.checkpoint_key(project.id, sha)
  end

  defp charged(project) do
    %{rows: [[amount]]} =
      Repo.query!(
        "SELECT amount FROM usage_resources WHERE tenant_id = $1 AND kind = 'retained_bytes' AND key = $2",
        [Ecto.UUID.dump!(project.tenant_id), "checkpoints/#{project.id}"]
      )

    amount
  end
end
