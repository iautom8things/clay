defmodule Clay.Storage.CheckpointsTest do
  use Clay.DataCase, async: true
  @moduletag area: :storage
  import Clay.StorageFixtures
  alias Clay.Storage.{Checkpoints, Local}
  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    {actor, project} = project_fixture(Path.join(directory, "project"))
    {:ok, lease} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())

    %{
      actor: actor,
      project: project,
      lease: lease,
      backend: {Local, %{root: Path.join(directory, "objects")}}
    }
  end

  test "malformed writer sessions and missing checkpoints refuse", c do
    assert {:error, :invalid_session} = Checkpoints.acquire(c.actor, c.project, "not-a-uuid")
    assert {:error, :no_checkpoint} = Checkpoints.presign_download(c.actor, c.project, c.backend)
    assert {:ok, %{version: 0, sha256: nil}} = Checkpoints.current(c.actor, c.project)
  end

  test "staging round trip, content address and monotonically increasing version", context do
    %{actor: actor, project: project, lease: lease, backend: backend} = context
    assert {:ok, %{version: 0, sha256: nil}} = Checkpoints.current(actor, project)
    assert {:ok, claim} = Checkpoints.stage(actor, project, lease.token, "checkpoint", backend)

    assert {:ok, %{version: 1, key: key}} =
             Checkpoints.promote(actor, project, lease.token, 0, claim, backend)

    assert key == "checkpoints/#{project.id}/#{Clay.Storage.sha256("checkpoint")}"
    assert {:ok, "checkpoint"} = Clay.Storage.call(backend, :get, [key])

    assert {:ok, %{version: 2}} =
             Checkpoints.promote(actor, project, lease.token, 1, claim, backend)
  end

  test "a stale base cannot change the pointer", context do
    %{actor: actor, project: project, lease: lease, backend: backend} = context
    {:ok, first} = Checkpoints.stage(actor, project, lease.token, "first", backend)
    {:ok, second} = Checkpoints.stage(actor, project, lease.token, "second", backend)

    assert {:ok, %{version: 1}} =
             Checkpoints.promote(actor, project, lease.token, 0, first, backend)

    assert {:error, :stale_version} =
             Checkpoints.promote(actor, project, lease.token, 0, second, backend)

    assert {:ok, %{version: 1, sha256: sha}} = Checkpoints.current(actor, project)
    assert sha == first.sha256
  end

  test "HEAD rejects forged sizes, checksums and staging prefixes", context do
    %{actor: actor, project: project, lease: lease, backend: backend} = context
    {:ok, claim} = Checkpoints.stage(actor, project, lease.token, "first", backend)

    for forged <- [%{claim | size: 1}, %{claim | sha256: Clay.Storage.sha256("other")}] do
      assert {:error, :object_mismatch} =
               Checkpoints.promote(actor, project, lease.token, 0, forged, backend)
    end

    assert {:error, :invalid_staging_key} =
             Checkpoints.promote(
               actor,
               project,
               lease.token,
               0,
               %{claim | key: "staging/#{Ecto.UUID.generate()}/object"},
               backend
             )

    assert {:ok, %{version: 0}} = Checkpoints.current(actor, project)
  end

  test "an expired writer cannot publish and a replacement lease fences its staging", context do
    %{actor: actor, project: project, lease: lease, backend: backend} = context
    Ecto.Adapters.SQL.query!(Repo, "SET LOCAL TIME ZONE 'Pacific/Honolulu'", [])
    {:ok, claim} = Checkpoints.stage(actor, project, lease.token, "first", backend)
    record = Repo.get!(Clay.Projects.Record, project.id)

    record
    |> Ecto.Changeset.change(
      storage_lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
    )
    |> Repo.update!()

    assert {:error, :writer_conflict} =
             Checkpoints.promote(actor, project, lease.token, 0, claim, backend)

    {:ok, replacement} = Checkpoints.acquire(actor, project, lease.session_id)

    assert {:error, :invalid_staging_key} =
             Checkpoints.promote(actor, project, replacement.token, 0, claim, backend)

    assert {:error, :writer_conflict} = Checkpoints.release(actor, project, lease.token)
    assert {:ok, :released} = Checkpoints.release(actor, project, replacement.token)
  end

  test "other tenants are denied before object access or signing", context do
    %{project: project, lease: lease, backend: backend} = context
    stranger = Clay.AccountsFixtures.user_scope_fixture()
    assert {:error, :forbidden} = Checkpoints.current(stranger, project)
    assert {:error, :forbidden} = Checkpoints.acquire(stranger, project, Ecto.UUID.generate())
    assert {:error, :forbidden} = Checkpoints.release(stranger, project, lease.token)
    assert {:error, :forbidden} = Checkpoints.presign_download(stranger, project, backend)

    assert {:error, :forbidden} =
             Checkpoints.presign_upload(
               stranger,
               project,
               lease.token,
               Clay.Storage.sha256("data"),
               4,
               backend
             )

    assert {:error, :forbidden} =
             Checkpoints.promote(stranger, project, lease.token, 0, %{}, backend)
  end

  test "a concurrent writer is refused and release permits the next writer", context do
    %{actor: actor, project: project, lease: lease} = context
    assert {:error, :writer_conflict} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())
    assert {:ok, :released} = Checkpoints.release(actor, project, lease.token)
    assert {:ok, %{base_version: 0}} = Checkpoints.acquire(actor, project, Ecto.UUID.generate())
  end
end
