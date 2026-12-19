defmodule Clay.RetentionExportObjectsTest do
  # shared: application storage configuration changed through the env helper
  use Clay.DataCase, async: false
  @moduletag area: :storage
  @moduletag :integration
  import Clay.StorageFixtures
  import Clay.RunnerFixtures
  alias Clay.{Chat, Runner, Storage, Uploads}
  alias Clay.Chat.{Event, PrivateEntry}
  alias Clay.Projects.Record
  alias Clay.Retention.Export
  alias Clay.Storage.{Archive, S3}
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {scope, project} = project_fixture(Path.join(tmp, "project"))
    File.mkdir_p!(Path.join(project.dir, ".clay/out/objects"))
    File.write!(Path.join(project.dir, "main.scad"), "cube(10);")
    mesh = "solid rendered\nendsolid rendered\n"
    File.write!(Path.join(project.dir, ".clay/out/objects/part.stl"), mesh)
    backend = {Storage.Local, %{root: Path.join(tmp, "objects")}}
    session = session_fixture(%{tenant_id: scope.tenant_id, project_id: project.id})
    %{scope: scope, project: project, backend: backend, session: session, mesh: mesh}
  end

  test "a remote-only real checkpoint exports printable bytes through verified worker artifacts",
       context do
    %{scope: scope, project: project, session: session, backend: backend, mesh: mesh} = context
    checkpoint = checkpoint(context, backend)
    claim = artifact(session, project, backend, mesh)
    File.rm_rf!(project.dir)

    assert {:ok, zip} = Export.build(scope, backend)
    files = unzip(zip)
    assert files[artifact_path(project, session, claim)] == mesh

    assert files[String.to_charlist("checkpoints/#{project.id}.tar.zst")] ==
             File.read!(checkpoint)

    recovered = Path.join(context.tmp_dir, "recovered")
    assert :ok = Archive.unpack(checkpoint, recovered)
    assert File.read!(Path.join(recovered, "main.scad")) == "cube(10);"
    # The checkpoint carries the view set's mesh too; the export's printable
    # bytes still come from the verified artifact above.
    assert File.read!(Path.join(recovered, ".clay/out/objects/part.stl")) == mesh
  end

  test "a remote-only checkpoint without a printable artifact fails instead of omitting STL",
       context do
    checkpoint(context, context.backend)
    File.rm_rf!(context.project.dir)
    assert {:error, :missing_printable_artifact} = Export.build(context.scope, context.backend)
  end

  test "a stale control directory without STL cannot bypass printable completeness", context do
    checkpoint = checkpoint(context, context.backend)
    File.rm_rf!(context.project.dir)
    File.mkdir_p!(context.project.dir)
    File.write!(Path.join(context.project.dir, "main.scad"), "cube(1);")

    assert {:error, :missing_printable_artifact} = Export.build(context.scope, context.backend)

    claim = artifact(context.session, context.project, context.backend, context.mesh)
    assert {:ok, zip} = Export.build(context.scope, context.backend)
    files = unzip(zip)
    assert files[artifact_path(context.project, context.session, claim)] == context.mesh

    assert files[String.to_charlist("checkpoints/#{context.project.id}.tar.zst")] ==
             File.read!(checkpoint)
  end

  test "actual local STL satisfies printable completeness for a checkpointed project", context do
    checkpoint(context, context.backend)
    assert {:ok, zip} = Export.build(context.scope, context.backend)
    files = unzip(zip)

    assert files[String.to_charlist("projects/#{context.project.id}/.clay/out/objects/part.stl")] ==
             context.mesh
  end

  test "artifacts with the same object UUID under different leases export distinct bytes",
       context do
    first = artifact(context.session, context.project, context.backend, context.mesh)
    ["staging", session, project, _lease, object] = String.split(first["key"], "/")
    bytes = "solid second\nendsolid second\n"

    second = %{
      first
      | "key" => "staging/#{session}/#{project}/#{Ecto.UUID.generate()}/#{object}",
        "size" => byte_size(bytes),
        "sha256" => Storage.sha256(bytes)
    }

    assert :ok = Storage.call(context.backend, :put, [second["key"], bytes])
    assert {:ok, 2} = Runner.append(Repo, context.session.id, 2, "artifact", second)
    assert {:ok, zip} = Export.build(context.scope, context.backend)
    assert {:ok, entries} = :zip.extract(zip, [:memory])
    paths = Enum.map(entries, &elem(&1, 0))
    assert length(paths) == length(Enum.uniq(paths))
    files = Map.new(entries)
    assert files[artifact_path(context.project, context.session, first)] == context.mesh
    assert files[artifact_path(context.project, context.session, second)] == bytes
  end

  test "distinct claims for the same destination fail before overwriting export bytes", context do
    object = Ecto.UUID.generate()
    key = "staging/#{context.session.id}/#{context.project.id}/#{Ecto.UUID.generate()}/#{object}"

    claim = %{
      "key" => key,
      "name" => object,
      "size" => byte_size(context.mesh),
      "sha256" => Storage.sha256(context.mesh)
    }

    assert :ok = Storage.call(context.backend, :put, [key, context.mesh])
    assert {:ok, 1} = Runner.append(Repo, context.session.id, 1, "artifact", claim)

    assert {:ok, 2} =
             Runner.append(Repo, context.session.id, 2, "artifact", Map.delete(claim, "name"))

    assert {:error, :eexist} = Export.build(context.scope, context.backend)
  end

  test "missing and changed worker artifacts fail the export", context do
    claim = artifact(context.session, context.project, context.backend, context.mesh)
    assert :ok = Storage.call(context.backend, :delete, [claim["key"]])
    assert {:error, :invalid_artifact} = Export.build(context.scope, context.backend)
    assert :ok = Storage.call(context.backend, :put, [claim["key"], "replacement"])
    assert {:error, :invalid_artifact} = Export.build(context.scope, context.backend)
  end

  test "an artifact changed between HEAD and GET cannot enter a successful export", context do
    key =
      "staging/#{context.session.id}/#{context.project.id}/#{Ecto.UUID.generate()}/#{Ecto.UUID.generate()}"

    claim = %{
      "key" => key,
      "name" => "part.stl",
      "size" => byte_size(context.mesh),
      "sha256" => Storage.sha256(context.mesh)
    }

    assert {:ok, 1} = Runner.append(Repo, context.session.id, 1, "artifact", claim)

    headers = [
      {"etag", "matching-etag"},
      {"x-amz-checksum-sha256", Base.encode64(:crypto.hash(:sha256, context.mesh))}
    ]

    replies = [
      {200, headers, context.mesh},
      {200, String.duplicate("x", byte_size(context.mesh))}
    ]

    agent = start_supervised!({Agent, fn -> replies end})

    http =
      start_supervised!(
        {Bandit, plug: {Clay.VersionStoragePlug, {self(), agent}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(http)

    config = %{
      endpoint: "http://127.0.0.1:#{port}",
      bucket: "test",
      region: "us-east-1",
      access_key_id: "test",
      secret_access_key: "test"
    }

    assert {:error, :invalid_artifact} = Export.build(context.scope, {S3, config})
    assert_receive {:version_request, "HEAD", _, _, _}
    assert_receive {:version_request, "GET", _, _, _}
  end

  test "claims for another project's or session's artifact cannot export those bytes", context do
    {_other, other_project} = project_fixture(Path.join(context.tmp_dir, "other"))

    other_session =
      session_fixture(%{tenant_id: other_project.tenant_id, project_id: other_project.id})

    claim = artifact(other_session, other_project, context.backend, "other tenant STL")
    assert {:ok, 1} = Runner.append(Repo, context.session.id, 1, "artifact", claim)
    assert {:error, :invalid_artifact} = Export.build(context.scope, context.backend)
  end

  test "published and private upload claims export their owned bytes once", context do
    upload = upload(context.project, context.backend, "uploaded mesh")
    {:ok, _} = Chat.append_private(context.project, staged_upload: upload)

    assert {:ok, zip} = Export.build(context.scope, context.backend)
    assert {:ok, entries} = :zip.extract(zip, [:memory])

    assert Enum.count(entries, fn {path, _} -> path == upload_path(context.project, upload) end) ==
             1

    assert Map.new(entries)[upload_path(context.project, upload)] == "uploaded mesh"
  end

  test "missing and truncated uploaded bytes fail the export", context do
    claim = upload(context.project, context.backend, "uploaded mesh")
    assert :ok = Storage.call(context.backend, :delete, [claim["key"]])
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)
    assert :ok = Storage.call(context.backend, :put, [claim["key"], "short"])
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)

    # Project storage, without an upload bucket, expires nothing.
    assert :ok = Storage.call(context.backend, :delete, [claim["key"]])
    recorded_days_ago(context.project, claim, 7)
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)
  end

  test "uploads the bucket expired are left out; recent missing uploads still fail", context do
    bucket = upload_bucket(context.tmp_dir)
    gone = upload(context.project, bucket, "expired mesh")
    kept = upload(context.project, bucket, "late mesh")
    assert :ok = Storage.call(bucket, :delete, [gone["key"]])
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)

    for claim <- [gone, kept], do: recorded_days_ago(context.project, claim, 7)

    assert {:ok, zip} = Export.build(context.scope, context.backend)
    files = unzip(zip)
    refute Map.has_key?(files, upload_path(context.project, gone))
    assert files[upload_path(context.project, kept)] == "late mesh"

    assert :ok = Storage.call(bucket, :put, [kept["key"], "short"])
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)
  end

  test "an upload's seven days start when control signed its POST, not when it was recorded",
       context do
    bucket = upload_bucket(context.tmp_dir)
    week_ago = DateTime.utc_now() |> DateTime.add(-7, :day) |> DateTime.to_iso8601()

    gone =
      upload(context.project, bucket, "picked a week before send", %{"signed_at" => week_ago})

    assert :ok = Storage.call(bucket, :delete, [gone["key"]])

    assert {:ok, zip} = Export.build(context.scope, context.backend)
    refute Map.has_key?(unzip(zip), upload_path(context.project, gone))
  end

  test "a missing upload recorded at a time that isn't text counts as recent", context do
    bucket = upload_bucket(context.tmp_dir)
    gone = upload(context.project, bucket, "mesh")
    assert :ok = Storage.call(bucket, :delete, [gone["key"]])
    recorded_at(context.project, gone, %{"not" => "a time"})
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)
  end

  test "foreign upload keys and unsafe download filenames fail without exporting other data",
       context do
    {_other, other_project} = project_fixture(Path.join(context.tmp_dir, "other"))
    foreign = upload(other_project, context.backend, "other tenant STL")
    Chat.append(context.project, :status, staged_upload: foreign)
    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)

    Repo.delete_all(from(e in Event, where: e.project_id == ^context.project.id))
    owned = upload(context.project, context.backend, "owned mesh")
    Repo.delete_all(from(e in Event, where: e.project_id == ^context.project.id))

    {:ok, _} =
      Chat.append_private(context.project,
        staged_upload: %{owned | "client_name" => "../escape.stl"}
      )

    assert {:error, :invalid_upload} = Export.build(context.scope, context.backend)

    assert Repo.aggregate(
             from(p in PrivateEntry, where: p.project_slug == ^context.project.id),
             :count
           ) == 1
  end

  @tag :minio
  test "hosted remote-only exports read browser uploads from their separate bucket and verified STL artifacts",
       context do
    config = minio_config()
    uploads = minio_config()
    backend = {S3, config}
    assert %{status: 200} = bucket_request(config, :put)
    assert %{status: 200} = bucket_request(uploads, :put)

    {_other, other_project} = project_fixture(Path.join(context.tmp_dir, "other"))

    other_session =
      session_fixture(%{tenant_id: other_project.tenant_id, project_id: other_project.id})

    on_exit(fn ->
      for cfg <- [config, uploads] do
        S3.purge_project(cfg, context.project.id)
        S3.purge_project(cfg, other_project.id)
        bucket_request(cfg, :delete)
      end
    end)

    checkpoint = checkpoint(context, backend)
    mesh = artifact(context.session, context.project, backend, context.mesh)
    artifact(other_session, other_project, backend, "other tenant STL")
    input = "solid cloud_input\nendsolid cloud_input\n"
    assert {:ok, post} = Uploads.PostPolicy.sign(uploads, context.project.id, "input.stl")
    assert %{status: 204} = post(%{post | url: S3.url(uploads, "")}, input)
    key = post.fields["key"]
    entry = %{client_name: "input.stl", client_size: byte_size(input)}
    assert :ok = Uploads.record(context.project, %{key: key}, entry, "model")
    claim = Map.new(entry, fn {k, v} -> {to_string(k), v} end) |> Map.put("key", key)
    File.rm_rf!(context.project.dir)
    set_env(:upload_s3, uploads)
    set_env(:hosted, true)
    set_env(:project_storage, backend)

    assert {:ok, zip} = Clay.Accounts.export_data(context.scope)
    files = unzip(zip)
    assert files[upload_path(context.project, claim)] == input
    assert files[artifact_path(context.project, context.session, mesh)] == context.mesh

    assert files[String.to_charlist("checkpoints/#{context.project.id}.tar.zst")] ==
             File.read!(checkpoint)

    account = Jason.decode!(files[~c"account.json"])
    assert Enum.map(account["projects"], & &1["id"]) == [context.project.id]
    refute Enum.any?(Map.values(files), &String.contains?(&1, "other tenant STL"))
    assert :ok = S3.delete(uploads, key)
    assert {:error, :invalid_upload} = Clay.Accounts.export_data(context.scope)
  end

  defp checkpoint(context, backend) do
    path = Path.join(context.tmp_dir, "current.tar.zst")
    assert {:ok, packed} = Archive.pack(context.project.dir, path)

    assert :ok =
             Storage.call(backend, :put, [
               "checkpoints/#{context.project.id}/#{packed.sha256}",
               File.read!(path)
             ])

    Repo.get!(Record, context.project.id)
    |> change(checkpoint_sha256: packed.sha256)
    |> Repo.update!()

    path
  end

  defp artifact(session, project, backend, bytes) do
    key = "staging/#{session.id}/#{project.id}/#{Ecto.UUID.generate()}/#{Ecto.UUID.generate()}"

    claim = %{
      "key" => key,
      "name" => "part.stl",
      "size" => byte_size(bytes),
      "sha256" => Storage.sha256(bytes)
    }

    assert :ok = Storage.call(backend, :put, [key, bytes])
    assert {:ok, 1} = Runner.append(Repo, session.id, 1, "artifact", claim)
    claim
  end

  defp upload(project, backend, bytes, extra \\ %{}) do
    key = "staging/#{project.id}/#{Ecto.UUID.generate()}.stl"

    claim =
      Map.merge(
        %{"key" => key, "client_name" => "input.stl", "client_size" => byte_size(bytes)},
        extra
      )

    assert :ok = Storage.call(backend, :put, [key, bytes])
    Chat.append(project, :status, staged_upload: claim)
    claim
  end

  # The upload bucket, served from a directory (the returned backend), so a
  # missing object gets S3's 404.
  defp upload_bucket(tmp) do
    root = Path.join(tmp, "uploads")

    store =
      start_supervised!(
        {Bandit,
         plug: {Clay.Test.ObjectStorePlug, %{test: self(), root: root}},
         ip: {127, 0, 0, 1},
         port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(store)

    set_env(:upload_s3, %{
      endpoint: "http://127.0.0.1:#{port}",
      bucket: "objects",
      region: "us-east-1",
      access_key_id: "test",
      secret_access_key: "test"
    })

    {Storage.Local, %{root: root}}
  end

  defp recorded_days_ago(project, claim, days) do
    at = DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.to_iso8601()
    recorded_at(project, claim, at)
  end

  defp recorded_at(project, claim, at) do
    event =
      Repo.one!(
        from e in Event,
          where:
            e.project_id == ^project.id and
              fragment("?->'staged_upload'->>'key'", e.entry) == ^claim["key"]
      )

    event |> change(entry: Map.put(event.entry, "at", at)) |> Repo.update!()
  end

  defp upload_path(project, claim),
    do:
      String.to_charlist(
        "uploads/#{project.id}/#{Path.basename(claim["key"])}/#{claim["client_name"]}"
      )

  defp artifact_path(project, session, claim),
    do:
      String.to_charlist(
        "artifacts/#{project.id}/#{session.id}/#{Path.basename(Path.dirname(claim["key"]))}/#{Path.basename(claim["key"])}/#{claim["name"]}"
      )

  defp unzip(zip) do
    assert {:ok, entries} = :zip.extract(zip, [:memory])
    Map.new(entries)
  end

  defp set_env(key, value) do
    previous = Application.fetch_env(:clay, key)
    Application.put_env(:clay, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, key, value)
        :error -> Application.delete_env(:clay, key)
      end
    end)
  end
end
