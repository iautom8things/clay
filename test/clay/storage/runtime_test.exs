defmodule Clay.Storage.RuntimeTest do
  # shared: application config project_storage is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  @moduletag :integration
  use Oban.Testing, repo: Clay.Repo
  import Clay.StorageFixtures
  alias Clay.Storage.Checkpoints
  @moduletag :minio
  @moduletag :tmp_dir
  @runtime Path.expand("../../../config/runtime.exs", __DIR__)
  @variables ~w(CLAY_PROJECT_BUCKET CLAY_PROJECT_KMS_KEY_ID CLAY_STORAGE_ENDPOINT AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN)

  test "runtime selects S3 and the default checkpoint API performs a real round trip", %{
    tmp_dir: directory
  } do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    previous_env = Map.new(@variables, &{&1, System.get_env(&1)})
    previous_backend = Application.fetch_env(:clay, :project_storage)

    on_exit(fn ->
      for {key, value} <- previous_env do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end

      case previous_backend do
        {:ok, value} -> Application.put_env(:clay, :project_storage, value)
        :error -> Application.delete_env(:clay, :project_storage)
      end

      delete_bucket(config)
    end)

    System.put_env(%{
      "CLAY_PROJECT_BUCKET" => config.bucket,
      "CLAY_STORAGE_ENDPOINT" => config.endpoint,
      "AWS_REGION" => config.region,
      "AWS_ACCESS_KEY_ID" => config.access_key_id,
      "AWS_SECRET_ACCESS_KEY" => config.secret_access_key
    })

    System.delete_env("AWS_SESSION_TOKEN")
    System.put_env("CLAY_PROJECT_KMS_KEY_ID", "arn:aws:kms:us-east-1:123456789012:key/test-key")
    clay = Config.Reader.read!(@runtime, env: :test, target: :host) |> Keyword.fetch!(:clay)

    assert {Clay.Storage.S3, %{kms_key_id: "arn:aws:kms:us-east-1:123456789012:key/test-key"}} =
             clay[:project_storage]

    System.delete_env("CLAY_PROJECT_KMS_KEY_ID")
    clay = Config.Reader.read!(@runtime, env: :test, target: :host) |> Keyword.fetch!(:clay)
    assert {Clay.Storage.S3, loaded} = clay[:project_storage]
    assert loaded.session_token == nil
    assert loaded.kms_key_id == nil
    Application.put_env(:clay, :project_storage, clay[:project_storage])
    {actor, project} = project_fixture(directory)
    {:ok, lease} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())
    data = "runtime checkpoint"

    {:ok, policy} =
      Checkpoints.presign_upload(
        actor,
        project,
        lease.token,
        Clay.Storage.sha256(data),
        byte_size(data)
      )

    assert %{status: 204} = post(policy, data)

    assert {:ok, %{version: 1}} =
             Checkpoints.promote(
               actor,
               project,
               lease.token,
               0,
               Map.take(policy, [:key, :sha256, :size])
             )

    {:ok, url} = Checkpoints.presign_download(actor, project)
    assert %{status: 200, body: ^data} = Req.get!(url, decode_body: false)

    old = DateTime.add(DateTime.utc_now(), -40, :day)

    for version <- 2..22 do
      {:ok, claim} = Checkpoints.stage(actor, project, lease.token, "runtime-#{version}")

      assert {:ok, %{version: ^version}} =
               Checkpoints.promote(actor, project, lease.token, version - 1, claim)
    end

    Repo.update_all(Clay.Storage.Checkpoint, set: [inserted_at: old])
    cron = Application.fetch_env!(:clay, Oban)[:plugins] |> Keyword.fetch!(Oban.Cron)
    assert {"0 3 * * *", Clay.Storage.PruneWorker} in cron[:crontab]
    assert :ok = Oban.Cron.validate(cron)
    assert :ok = perform_job(Clay.Storage.PruneWorker, %{})
    assert_enqueued(worker: Clay.Storage.PruneWorker, args: %{project_id: project.id})
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :default)

    assert {:error, :not_found} =
             Clay.Storage.S3.head(
               loaded,
               Checkpoints.checkpoint_key(project.id, Clay.Storage.sha256(data))
             )

    assert Repo.aggregate(Clay.Storage.Checkpoint, :count) == 20
    assert {:ok, %{version: 22}} = Checkpoints.current(actor, project)
    {:ok, url} = Checkpoints.presign_download(actor, project)
    assert %{status: 200, body: "runtime-22"} = Req.get!(url, decode_body: false)
  end
end
