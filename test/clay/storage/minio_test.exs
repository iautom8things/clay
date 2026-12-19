defmodule Clay.Storage.MinioTest do
  use Clay.DataCase, async: true
  @moduletag area: :storage
  @moduletag :integration
  import Clay.StorageFixtures
  alias Clay.Storage.{Archive, Checkpoints, S3}
  @moduletag :minio
  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    on_exit(fn -> delete_bucket(config) end)
    {actor, project} = project_fixture(Path.join(directory, "source"))
    {:ok, lease} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())
    %{actor: actor, project: project, lease: lease, backend: {S3, config}, config: config}
  end

  test "tar.zst survives a signed POST, HEAD, promotion, presigned GET and unpack", context do
    %{actor: actor, project: project, lease: lease, backend: backend, tmp_dir: directory} =
      context

    File.mkdir_p!(Path.join(project.dir, ".codex/sessions"))
    File.write!(Path.join(project.dir, "main.scad"), "cube(10);")
    File.write!(Path.join(project.dir, ".codex/sessions/state.jsonl"), "session")

    for cache <- [".clay/out", ".clay/plugins/runs/run/work", ".clay/frames/video"] do
      File.mkdir_p!(Path.join(project.dir, cache))
      File.write!(Path.join([project.dir, cache, "cache"]), "excluded")
    end

    {:ok, archive} = Archive.pack(project.dir, Path.join(directory, "checkpoint.tar.zst"))
    data = File.read!(archive.path)

    assert {:ok, post} =
             Checkpoints.presign_upload(
               actor,
               project,
               lease.token,
               archive.sha256,
               archive.size,
               backend
             )

    assert %{status: 204} = post(post, data)
    claim = Map.take(post, [:key, :sha256, :size])

    assert {:ok, %{version: 1}} =
             Checkpoints.promote(actor, project, lease.token, 0, claim, backend)

    assert {:ok, url} = Checkpoints.presign_download(actor, project, backend)
    assert %{status: 200, body: ^data} = Req.get!(url, decode_body: false)
    downloaded = Path.join(directory, "download.tar.zst")
    File.write!(downloaded, data)
    destination = Path.join(directory, "restored")
    assert :ok = Archive.unpack(downloaded, destination)
    assert File.read!(Path.join(destination, "main.scad")) == "cube(10);"
    assert File.read!(Path.join(destination, ".codex/sessions/state.jsonl")) == "session"

    # .clay/out keeps only the view set (Clay.Storage.Mirror), so its cache stays out.
    refute File.exists?(Path.join(destination, ".clay/out/cache"))

    for cache <- [".clay/plugins/runs/run/work", ".clay/frames"],
        do: refute(File.exists?(Path.join(destination, cache)))

    assert {:error, :stale_version} =
             Checkpoints.promote(actor, project, lease.token, 0, claim, backend)
  end

  test "MinIO rejects an oversized POST, incorrect checksum and changed key", context do
    %{actor: actor, project: project, lease: lease, backend: backend, config: config} = context
    oversized = "too large"

    {:ok, policy} =
      Checkpoints.presign_upload(
        actor,
        project,
        lease.token,
        Clay.Storage.sha256(oversized),
        4,
        backend
      )

    assert %{status: status} = post(policy, oversized)
    assert status in [400, 403]
    assert {:error, :not_found} = S3.head(config, policy.key)

    {:ok, policy} =
      Checkpoints.presign_upload(
        actor,
        project,
        lease.token,
        Clay.Storage.sha256("good"),
        4,
        backend
      )

    assert %{status: 400} = post(policy, "evil")
    changed = %{policy | fields: Map.put(policy.fields, "key", "staging/another/object")}
    assert %{status: 403} = post(changed, "good")
  end

  test "conditional copy refuses a source replaced after HEAD", %{config: config} do
    assert :ok = S3.put(config, "staging/source", "first")
    assert {:ok, metadata} = S3.head(config, "staging/source")
    assert :ok = S3.put(config, "staging/source", "replacement")

    assert {:error, :object_changed} =
             S3.copy(config, "staging/source", "checkpoints/destination", metadata)

    assert {:error, :not_found} = S3.get(config, "checkpoints/destination")
    assert :ok = S3.delete(config, "staging/source")
  end
end
