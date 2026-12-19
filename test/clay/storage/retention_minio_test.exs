defmodule Clay.Storage.RetentionMinioTest do
  use Clay.DataCase, async: true
  @moduletag area: :storage
  @moduletag :integration
  import Clay.StorageFixtures
  alias Clay.{Storage, Usage}
  alias Clay.Storage.{Checkpoint, Checkpoints, S3}
  @moduletag :minio
  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)
    on_exit(fn -> delete_bucket(config) end)
    {actor, project} = project_fixture(directory)
    now = DateTime.utc_now()

    {:ok, account} =
      Usage.configure_account(actor.tenant_id, :pro, now, DateTime.add(now, 30, :day))

    {:ok, lease} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())

    %{
      actor: actor,
      project: project,
      lease: lease,
      backend: {S3, config},
      config: config,
      account: account
    }
  end

  test "prunes real objects to 20 recent versions plus 30 daily checkpoints and is idempotent",
       ctx do
    now = DateTime.utc_now()

    checkpoints =
      for day <- 0..30, n <- 1..2 do
        version = day * 2 + n
        promote(ctx, version, "checkpoint-#{version}", DateTime.add(now, day - 30, :day))
      end

    latest = for version <- 63..87, do: promote(ctx, version, "checkpoint-#{version}", now)
    all = checkpoints ++ latest
    assert charged(ctx) == Enum.sum(Enum.map(all, & &1.size))

    assert {:ok, %{versions: 38, objects: 38}} = Checkpoints.prune(ctx.project, ctx.backend, now)
    kept = Repo.all(from c in Checkpoint, where: c.project_id == ^ctx.project.id)
    assert length(kept) == 49
    assert Enum.all?(68..87, fn version -> Enum.any?(kept, &(&1.version == version)) end)
    assert Enum.any?(kept, &(&1.version == 4))
    refute Enum.any?(kept, &(&1.version in [1, 2, 3, 62, 63, 67]))

    for checkpoint <- all do
      key = Checkpoints.checkpoint_key(ctx.project.id, checkpoint.sha256)

      if Enum.any?(kept, &(&1.id == checkpoint.id)) do
        assert {:ok, %{size: size}} = S3.head(ctx.config, key)
        assert size == checkpoint.size
      else
        assert {:error, :not_found} = S3.head(ctx.config, key)
      end
    end

    assert charged(ctx) == Enum.sum(Enum.map(kept, & &1.size))
    assert {:ok, %{version: 87, sha256: sha}} = Checkpoints.current(ctx.actor, ctx.project)

    assert {:ok, "checkpoint-87"} =
             S3.get(ctx.config, Checkpoints.checkpoint_key(ctx.project.id, sha))

    assert {:ok, %{versions: 0, objects: 0}} = Checkpoints.prune(ctx.project, ctx.backend, now)
  end

  test "shared content survives expired references and is charged only once", ctx do
    old = DateTime.add(DateTime.utc_now(), -40, :day)
    first = promote(ctx, 1, "same", old)
    for version <- 2..21, do: promote(ctx, version, "data-#{version}", old)
    promote(ctx, 22, "same", old)
    before = charged(ctx)
    assert before == 4 + Enum.sum(for version <- 2..21, do: byte_size("data-#{version}"))
    assert {:ok, %{versions: 2, objects: 1}} = Checkpoints.prune(ctx.project, ctx.backend)

    assert {:ok, "same"} =
             S3.get(ctx.config, Checkpoints.checkpoint_key(ctx.project.id, first.sha256))

    assert charged(ctx) == before - byte_size("data-2")
  end

  test "quota includes earlier checkpoints, other projects and current-byte resources", ctx do
    set_limit(ctx, 15)
    assert {:ok, _} = Usage.put_resource(ctx.actor.tenant_id, :current_bytes, "media", 3)
    promote(ctx, 1, "12345678")
    promote(ctx, 2, "abcd")
    promote(ctx, 3, "12345678")
    assert charged(ctx) == 12
    assert_rejected(ctx, 3, "x", :storage_cap)

    {:ok, project} =
      Clay.Projects.create(ctx.actor, "Other", workspace: Path.dirname(ctx.project.dir))

    {:ok, lease} = Checkpoints.acquire(ctx.actor, project, Ecto.UUID.generate())
    assert_rejected(%{ctx | project: project, lease: lease}, 0, "y", :storage_cap)
    assert {:ok, %{version: 0}} = Checkpoints.current(ctx.actor, project)
    assert charged(ctx) == 12
    assert Repo.aggregate(Checkpoint, :count) == 3
  end

  test "successful pruning frees capacity; failed deletion preserves history and quota for retry",
       ctx do
    old = DateTime.add(DateTime.utc_now(), -40, :day)

    for version <- 1..22,
        do: promote(ctx, version, String.pad_leading(Integer.to_string(version), 2, "0"), old)

    set_limit(ctx, 44)
    assert_rejected(ctx, 22, "more", :storage_cap)
    bad_backend = {S3, %{ctx.config | secret_access_key: "incorrect-local-test-key"}}
    assert {:error, {:s3, 403}} = Checkpoints.prune(ctx.project, bad_backend)
    assert charged(ctx) == 44
    assert Repo.aggregate(Checkpoint, :count) == 22
    assert {:ok, %{versions: 2, objects: 2}} = Checkpoints.prune(ctx.project, ctx.backend)
    assert charged(ctx) == 40
    promote(ctx, 23, "more")
    assert charged(ctx) == 44
  end

  test "imports a pre-retention current pointer before accounting for another promotion", ctx do
    data = "legacy"
    sha = Storage.sha256(data)
    assert :ok = S3.put(ctx.config, Checkpoints.checkpoint_key(ctx.project.id, sha), data)

    Repo.get!(Clay.Projects.Record, ctx.project.id)
    |> Ecto.Changeset.change(checkpoint_sha256: sha, storage_version: 1)
    |> Repo.update!()

    promote(ctx, 2, "new")
    assert charged(ctx) == 9
    assert Repo.aggregate(Checkpoint, :count) == 2
    assert {:ok, %{versions: 0, objects: 0}} = Checkpoints.prune(ctx.project, ctx.backend)
  end

  test "re-promotion restores an object deleted before a failed prune rolled back", ctx do
    old = DateTime.add(DateTime.utc_now(), -40, :day)

    checkpoints =
      for version <- 1..22,
          do: promote(ctx, version, String.pad_leading(Integer.to_string(version), 2, "0"), old)

    set_limit(ctx, 44)
    counter = start_supervised!({Agent, fn -> 0 end})
    backend = {Clay.Storage.FailSecondDelete, %{s3: ctx.config, counter: counter}}
    assert {:error, :delete_failed} = Checkpoints.prune(ctx.project, backend)
    assert Repo.aggregate(Checkpoint, :count) == 22
    assert charged(ctx) == 44

    missing =
      Enum.filter(checkpoints, fn checkpoint ->
        key = Checkpoints.checkpoint_key(ctx.project.id, checkpoint.sha256)
        S3.head(ctx.config, key) == {:error, :not_found}
      end)

    assert [deleted] = missing
    data = String.pad_leading(Integer.to_string(deleted.version), 2, "0")
    restored = promote(ctx, 23, data)
    assert restored.sha256 == deleted.sha256

    assert {:ok, ^data} =
             S3.get(ctx.config, Checkpoints.checkpoint_key(ctx.project.id, restored.sha256))

    assert charged(ctx) == 44
    assert {:ok, %{version: 23, sha256: sha}} = Checkpoints.current(ctx.actor, ctx.project)
    assert sha == restored.sha256
    assert {:ok, %{versions: 3, objects: 2}} = Checkpoints.prune(ctx.project, ctx.backend)
    assert {:ok, ^data} = S3.get(ctx.config, Checkpoints.checkpoint_key(ctx.project.id, sha))
    assert charged(ctx) == 40
  end

  defp promote(ctx, version, data, time \\ DateTime.utc_now()) do
    {:ok, claim} = Checkpoints.stage(ctx.actor, ctx.project, ctx.lease.token, data, ctx.backend)

    assert {:ok, %{version: ^version}} =
             Checkpoints.promote(
               ctx.actor,
               ctx.project,
               ctx.lease.token,
               version - 1,
               claim,
               ctx.backend
             )

    checkpoint =
      Repo.one!(
        from c in Checkpoint, where: c.project_id == ^ctx.project.id and c.version == ^version
      )

    checkpoint |> Ecto.Changeset.change(inserted_at: time) |> Repo.update!()
  end

  defp assert_rejected(ctx, base, data, reason) do
    {:ok, claim} = Checkpoints.stage(ctx.actor, ctx.project, ctx.lease.token, data, ctx.backend)

    assert {:error, ^reason} =
             Checkpoints.promote(
               ctx.actor,
               ctx.project,
               ctx.lease.token,
               base,
               claim,
               ctx.backend
             )

    assert {:error, :not_found} =
             S3.head(ctx.config, Checkpoints.checkpoint_key(ctx.project.id, claim.sha256))

    assert {:ok, %{version: ^base}} = Checkpoints.current(ctx.actor, ctx.project)
  end

  defp set_limit(ctx, bytes) do
    ctx.account |> Ecto.Changeset.change(storage_limit_bytes: bytes) |> Repo.update!()
  end

  defp charged(ctx) do
    %{rows: [[amount]]} =
      Repo.query!(
        "SELECT amount FROM usage_resources WHERE tenant_id = $1 AND kind = 'retained_bytes' AND key = $2",
        [Ecto.UUID.dump!(ctx.actor.tenant_id), "checkpoints/#{ctx.project.id}"]
      )

    amount
  end
end
