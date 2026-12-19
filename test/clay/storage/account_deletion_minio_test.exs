defmodule Clay.Storage.AccountDeletionMinioTest do
  # shared: application config project_storage is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  @moduletag :integration
  import Clay.StorageFixtures
  alias Clay.{Accounts, Retention, Storage}
  alias Clay.Accounts.Tenant
  alias Clay.Projects.Record
  alias Clay.Storage.{S3, VersionPage}
  @moduletag :minio
  @moduletag :tmp_dir

  @tag timeout: to_timeout(minute: 5), ownership_timeout: to_timeout(minute: 6)
  test "configured deletion worker erases all S3 versions and tenant rows", %{tmp_dir: tmp} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)

    assert %{status: 200} =
             Req.put!(S3.url(config, ""),
               params: [{"versioning", ""}],
               body:
                 ~s(<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>),
               aws_sigv4: signing(config),
               decode_body: false
             )

    {scope, project} = project_fixture(Path.join(tmp, "project"))
    {_other, other_project} = project_fixture(Path.join(tmp, "other"))

    on_exit(fn ->
      S3.purge_project(config, project.id)
      S3.purge_project(config, other_project.id)
      bucket_request(config, :delete)
    end)

    File.mkdir_p!(project.dir)
    File.write!(Path.join(project.dir, "part.stl"), "solid part\nendsolid part\n")
    key = "checkpoints/#{project.id}/old"
    assert :ok = S3.put(config, key, "first version")
    assert :ok = S3.put(config, key, "second version")
    assert :ok = S3.delete(config, key)
    download = "downloads/#{project.id}/#{Storage.sha256("download snapshot")}"
    assert :ok = S3.put(config, download, "download snapshot")
    assert :ok = S3.put(config, download, "older download snapshot")
    assert :ok = S3.delete(config, download)

    for n <- 1..1001 do
      assert :ok = S3.put(config, "checkpoints/#{project.id}/history", "version #{n}")
    end

    checkpoint = "current opaque checkpoint"
    sha = Storage.sha256(checkpoint)
    assert :ok = S3.put(config, "checkpoints/#{project.id}/#{sha}", checkpoint)
    Repo.get!(Record, project.id) |> change(checkpoint_sha256: sha) |> Repo.update!()
    assert :ok = S3.put(config, "staging/session/#{project.id}/lease/object", "session staging")

    assert %{status: 200} =
             Req.put!(S3.url(config, "staging/#{project.id}/photo.stl"),
               body: "browser staging",
               aws_sigv4: signing(config),
               decode_body: false
             )

    assert :ok = S3.put(config, "checkpoints/#{other_project.id}/keep", "other tenant")

    previous = Application.fetch_env(:clay, :project_storage)
    Application.put_env(:clay, :project_storage, {S3, config})

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:clay, :project_storage, value)
        :error -> Application.delete_env(:clay, :project_storage)
      end
    end)

    assert {:ok, export} = Accounts.export_data(scope)
    {:ok, files} = :zip.extract(export, [:memory])
    files = Map.new(files)

    assert files[String.to_charlist("projects/#{project.id}/part.stl")] ==
             "solid part\nendsolid part\n"

    assert files[String.to_charlist("checkpoints/#{project.id}.tar.zst")] == checkpoint

    before = bucket_request(config, :get, "versions&encoding-type=url")
    assert {:ok, %{versions: versions}} = VersionPage.parse(before.body)
    assert length(versions) == 1000
    assert {:ok, _} = Accounts.delete_account(scope)

    Repo.get!(Tenant, scope.tenant_id)
    |> change(purge_after: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()

    job = Repo.one!(from(o in Oban.Job, where: o.worker == "Clay.Retention.DeletionJob"))
    assert :ok = Retention.DeletionJob.perform(job)
    assert nil == Repo.get(Tenant, scope.tenant_id)
    assert nil == Repo.get(Record, project.id)
    refute File.exists?(project.dir)
    after_purge = bucket_request(config, :get, "versions&encoding-type=url")
    assert {:ok, %{versions: [{other_key, _version}]}} = VersionPage.parse(after_purge.body)
    assert other_key == "checkpoints/#{other_project.id}/keep"
    assert {:ok, "other tenant"} = S3.get(config, other_key)
  end

  defp signing(config),
    do: [
      access_key_id: config.access_key_id,
      secret_access_key: config.secret_access_key,
      region: config.region,
      service: :s3
    ]
end
