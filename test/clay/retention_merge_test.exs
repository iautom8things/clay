defmodule Clay.RetentionMergeTest do
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :storage
  alias Clay.{Accounts, Repo, Retention, Storage}
  alias Clay.Accounts.Tenant
  alias Clay.Projects.Record
  alias Clay.Sandbox.{Attempt, Launcher}
  alias Clay.Storage.{Checkpoint, Checkpoints}
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Map.new([:sandbox, :session_signing_key], &{&1, Application.fetch_env(:clay, &1)})
    {state, config} = Clay.SandboxAPI.start()
    Application.put_env(:clay, :sandbox, config)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      for {key, old} <- previous do
        case old do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    {scope, project} = Clay.SandboxAPI.paid_project()
    dir = Path.join(tmp, "project")
    Repo.get!(Record, project.id) |> change(dir: dir) |> Repo.update!()
    project = %{project | dir: dir}
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "part.stl"), "solid part\nendsolid part\n")
    backend = {Storage.Local, %{root: Path.join(tmp, "objects")}}
    %{scope: scope, project: project, backend: backend, state: state}
  end

  test "deletion stops launcher attempts and erases checkpoint history, terminals and maintenance jobs",
       ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, running} = Launcher.reconcile(attempt.id)
    {:ok, lease} = Checkpoints.acquire(ctx.scope, ctx.project, attempt.session_id)
    promote(ctx, lease, "old checkpoint", 0)
    promote(ctx, lease, "current checkpoint", 1)
    Oban.insert!(Clay.Storage.PruneWorker.new(%{project_id: ctx.project.id}))

    assert {:ok, _} = Accounts.delete_account(ctx.scope)
    assert Repo.get!(Attempt, attempt.id).stop_requested_at
    assert Repo.get!(Attempt, attempt.id).state == :stopping
    assert {:error, :forbidden} = Launcher.design(ctx.scope, ctx.project)
    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)

    assert Repo.exists?(
             from(t in "sandbox_terminals", where: t.attempt_id == type(^attempt.id, Ecto.UUID))
           )

    assert length(running.task_ids) == 1

    Repo.get!(Tenant, ctx.scope.tenant_id)
    |> change(purge_after: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()

    assert {:ok, :deleted} = Retention.purge(ctx.scope.tenant_id, [ctx.backend])
    refute Repo.get(Attempt, attempt.id)
    refute Repo.get(Record, ctx.project.id)
    refute Repo.exists?(from(c in Checkpoint, where: c.project_id == ^ctx.project.id))
    refute Repo.exists?(from(t in "sandbox_terminals"))

    refute Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.args["attempt_id"] == ^attempt.id or j.args["project_id"] == ^ctx.project.id
             )
           )

    assert {:ok, []} = Retention.Files.entries(elem(ctx.backend, 1).root)
    assert map_size(Agent.get(ctx.state, & &1.tasks)) == 1
  end

  test "exports retained checkpoint bytes and launcher history without bootstrap credentials",
       ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    [task] = Agent.get(ctx.state, &Map.values(&1.tasks))

    bootstrap =
      task["Config"]["Env"]
      |> Enum.find(&String.starts_with?(&1, "CLAY_BOOTSTRAP_TOKEN="))
      |> String.replace_prefix("CLAY_BOOTSTRAP_TOKEN=", "")

    # The session took the task's bootstrap token hash when the launch opened it.
    assert {:ok, _session} = Launcher.exchange(bootstrap, "127.0.0.1")
    {:ok, lease} = Checkpoints.acquire(ctx.scope, ctx.project, attempt.session_id)
    old = promote(ctx, lease, "old checkpoint", 0)
    current = promote(ctx, lease, "current checkpoint", 1)

    assert {:ok, zip} = Retention.Export.build(ctx.scope, ctx.backend)
    assert {:ok, entries} = :zip.extract(zip, [:memory])
    files = Map.new(entries)
    account = Jason.decode!(files[~c"account.json"])
    assert [exported_attempt] = account["records"]["sandbox_attempts"]
    assert exported_attempt["id"] == attempt.id

    for field <- ~w(bootstrap_ciphertext bootstrap_hash request),
        do: refute(Map.has_key?(exported_attempt, field))

    assert [exported_session] = account["records"]["sessions"]
    refute Map.has_key?(exported_session, "bootstrap_token_hash")
    refute String.contains?(files[~c"account.json"], bootstrap)
    assert [project] = account["projects"]
    assert length(project["records"]["checkpoints"]) == 2

    assert files[String.to_charlist("checkpoints/#{ctx.project.id}.tar.zst")] ==
             "current checkpoint"

    assert files[String.to_charlist("checkpoints/#{ctx.project.id}/#{old.sha256}.tar.zst")] ==
             "old checkpoint"

    assert :ok = Storage.call(ctx.backend, :delete, [old.key])
    assert {:error, :enoent} = Retention.Export.build(ctx.scope, ctx.backend)
    assert {:ok, "current checkpoint"} = Storage.call(ctx.backend, :get, [current.key])
  end

  defp promote(ctx, lease, data, base) do
    assert {:ok, claim} =
             Checkpoints.stage(ctx.scope, ctx.project, lease.token, data, ctx.backend)

    assert {:ok, result} =
             Checkpoints.promote(ctx.scope, ctx.project, lease.token, base, claim, ctx.backend)

    result
  end
end
