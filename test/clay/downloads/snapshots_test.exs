defmodule Clay.Downloads.SnapshotsTest do
  # shared: application config download_origin, project_storage is global
  use Clay.TestCase, async: false
  @moduletag area: :storage
  @moduletag :integration

  import Clay.StorageFixtures
  alias Clay.{Downloads, Repo, Storage, Usage}
  alias Clay.Downloads.Snapshots
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :minio
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    config = minio_config()
    assert %{status: 200} = bucket_request(config, :put)

    versioning =
      "<VersioningConfiguration xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Status>Enabled</Status></VersioningConfiguration>"

    assert %{status: 200} = object_request(config, :put, "", "versioning", versioning)
    {actor, project} = Sandbox.unboxed_run(Repo, fn -> project_fixture(tmp) end)

    previous =
      Map.new([:project_storage, :download_origin], &{&1, Application.fetch_env(:clay, &1)})

    backend = {Storage.S3, config}
    Application.put_env(:clay, :project_storage, backend)
    Application.put_env(:clay, :download_origin, "https://download.clay.test")

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end

      for {key, version} <- versions(config) do
        assert %{status: 204} =
                 object_request(config, :delete, key, URI.encode_query(%{"versionId" => version}))
      end

      assert %{status: 204} = bucket_request(config, :delete)

      Sandbox.unboxed_run(Repo, fn ->
        tenant = Ecto.UUID.dump!(actor.tenant_id)
        Repo.query!("DELETE FROM public.usage_resources WHERE tenant_id = $1", [tenant])
        Repo.query!("DELETE FROM public.usage_accounts WHERE tenant_id = $1", [tenant])
        Repo.delete!(Repo.get!(Clay.Projects.Record, project.id))

        Repo.query!("DELETE FROM public.users_tokens WHERE user_id = $1", [
          Ecto.UUID.dump!(actor.user.id)
        ])

        Repo.delete!(Repo.get!(Clay.Accounts.User, actor.user.id))
        Repo.delete!(Repo.get!(Clay.Accounts.Tenant, actor.tenant_id))
      end)
    end)

    %{actor: actor, project: project, config: config, backend: backend}
  end

  test "aggregate cap denies preparation before any snapshot growth", %{
    actor: actor,
    project: project,
    config: config
  } do
    Sandbox.unboxed_run(Repo, fn ->
      configure(project, :free)

      assert {:ok, _} =
               Usage.put_resource(project.tenant_id, :current_bytes, "current", 600_000_000)

      assert {:ok, _} =
               Usage.put_resource(project.tenant_id, :retained_bytes, "retained", 400_000_000)

      File.write!(Path.join(project.dir, "model.stl"), "snapshot")
      assert {:error, :not_found} = Downloads.prepare(actor, project, "model.stl")
      assert resources(project) == [{"current", 600_000_000}, {"retained", 400_000_000}]
    end)

    assert versions(config) == []
  end

  test "unchanged downloads reuse one verified version even at the cap", %{
    actor: actor,
    project: project,
    config: config
  } do
    Sandbox.unboxed_run(Repo, fn ->
      File.write!(Path.join(project.dir, "model.stl"), "snapshot")
      assert {:ok, key} = Downloads.prepare(actor, project, "model.stl")
      assert resources(project) == [{key, 8}]
      assert Repo.get!(Clay.Usage.Account, project.tenant_id).plan == :free

      assert {:ok, _} =
               Usage.put_resource(
                 project.tenant_id,
                 :retained_bytes,
                 "other versions",
                 999_999_992
               )

      for _ <- 1..3, do: assert({:ok, ^key} = Downloads.prepare(actor, project, "model.stl"))
      assert [{^key, _}] = versions(config)

      File.write!(Path.join(project.dir, "model.stl"), "changed snapshot")
      assert {:error, :not_found} = Downloads.prepare(actor, project, "model.stl")
      assert [{^key, _}] = versions(config)
    end)
  end

  test "concurrent creation has one claimant and one stored version", %{
    project: project,
    config: config,
    backend: backend
  } do
    results = concurrent(1..8, fn _ -> Snapshots.publish(backend, project, "snapshot") end)
    key = key(project, "snapshot")
    assert Enum.any?(results, &(&1 == {:ok, key}))
    assert Enum.all?(results, &(&1 in [{:ok, key}, {:error, :not_found}]))
    assert [{^key, _}] = versions(config)

    Sandbox.unboxed_run(Repo, fn ->
      assert resources(project) == [{key, 8}]
      for _ <- results, do: assert({:ok, ^key} = Snapshots.publish(backend, project, "snapshot"))
    end)

    assert [{^key, _}] = versions(config)
  end

  test "concurrent different snapshots cannot exceed the last available bytes", %{
    project: project,
    config: config,
    backend: backend
  } do
    Sandbox.unboxed_run(Repo, fn ->
      configure(project, :free)

      assert {:ok, _} =
               Usage.put_resource(project.tenant_id, :retained_bytes, "retained", 999_999_997)
    end)

    results = concurrent(["one", "two"], &Snapshots.publish(backend, project, &1))
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :storage_cap})) == 1
    assert length(versions(config)) == 1

    Sandbox.unboxed_run(Repo, fn ->
      assert Enum.sum(Enum.map(resources(project), &elem(&1, 1))) == 1_000_000_000
    end)
  end

  test "a deletion marker cannot trigger an unaccounted replacement version", %{
    project: project,
    config: config,
    backend: backend
  } do
    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, key} = Snapshots.publish(backend, project, "snapshot")
      assert :ok = Storage.S3.delete(config, key)
      assert {:error, :not_found} = Snapshots.publish(backend, project, "snapshot")
      assert resources(project) == [{key, 8}]
      assert length(versions(config)) == 2
    end)
  end

  test "unknown write outcomes keep the durable claim and never write again", %{
    project: project,
    config: config
  } do
    server =
      start_supervised!(
        {Bandit,
         plug: {Clay.SnapshotFailurePlug, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(server)
    backend = {Storage.S3, %{config | endpoint: "http://127.0.0.1:#{port}"}}

    Sandbox.unboxed_run(Repo, fn ->
      assert {:error, {:s3, 503}} = Snapshots.publish(backend, project, "snapshot")
      assert_receive :snapshot_put_failed
      assert resources(project) == [{key(project, "snapshot"), 8}]
    end)

    Sandbox.unboxed_run(Repo, fn ->
      assert {:error, :not_found} = Snapshots.publish(backend, project, "snapshot")
      refute_receive :snapshot_put_failed
      assert resources(project) == [{key(project, "snapshot"), 8}]
    end)
  end

  test "conditional creation refuses to overwrite an existing version", %{
    project: project,
    config: config
  } do
    key = key(project, "snapshot")
    assert :ok = Storage.S3.put_new(config, key, "snapshot")
    assert {:error, :already_exists} = Storage.S3.put_new(config, key, "replacement")
    assert {:ok, "snapshot"} = Storage.S3.get(config, key)
    assert [{^key, _}] = versions(config)
  end

  test "creation preserves a configured paid plan and its larger quota", %{
    project: project,
    config: config,
    backend: backend
  } do
    Sandbox.unboxed_run(Repo, fn ->
      configure(project, :pro)

      assert {:ok, _} =
               Usage.put_resource(project.tenant_id, :retained_bytes, "retained", 1_000_000_000)

      assert {:ok, key} = Snapshots.publish(backend, project, "snapshot")
      assert Repo.get!(Clay.Usage.Account, project.tenant_id).plan == :pro
      assert [{^key, _}] = versions(config)
      assert Enum.sum(Enum.map(resources(project), &elem(&1, 1))) == 1_000_000_008
    end)
  end

  test "existing objects with different checksums are never reused or rewritten", %{
    project: project,
    config: config,
    backend: backend
  } do
    key = key(project, "snapshot")
    assert :ok = Storage.S3.put(config, key, "different")

    Sandbox.unboxed_run(Repo, fn ->
      assert {:error, :object_changed} = Snapshots.publish(backend, project, "snapshot")
      assert resources(project) == []
    end)

    assert [{^key, _}] = versions(config)
  end

  defp configure(project, plan) do
    now = DateTime.utc_now()

    assert {:ok, _} =
             Usage.configure_account(project.tenant_id, plan, now, DateTime.shift(now, month: 1))
  end

  defp key(project, data), do: "downloads/#{project.id}/#{Storage.sha256(data)}"

  defp resources(project) do
    %{rows: rows} =
      Repo.query!(
        "SELECT key, amount FROM public.usage_resources WHERE tenant_id = $1 ORDER BY key",
        [Ecto.UUID.dump!(project.tenant_id)]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  defp concurrent(items, fun) do
    items
    |> Task.async_stream(fn item -> Sandbox.unboxed_run(Repo, fn -> fun.(item) end) end,
      max_concurrency: 8,
      timeout: to_timeout(second: 15)
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp versions(config) do
    %{status: 200, body: body} = bucket_request(config, :get, "versions")

    for [_, key, id] <-
          Regex.scan(~r/<Key>([^<]+)<\/Key>.*?<VersionId>([^<]+)<\/VersionId>/s, body),
        do: {key, id}
  end

  defp object_request(config, method, key, query, body \\ "") do
    Req.request!(
      method: method,
      url: Storage.S3.url(config, key) <> "?" <> query,
      body: body,
      decode_body: false,
      retry: false,
      aws_sigv4: [
        access_key_id: config.access_key_id,
        secret_access_key: config.secret_access_key,
        region: config.region,
        service: :s3
      ]
    )
  end
end
