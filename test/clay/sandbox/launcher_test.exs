defmodule Clay.Sandbox.LauncherTest do
  # shared: application config byo_kms, sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  import Clay.AccountsFixtures
  alias Clay.Accounts.Scope
  alias Clay.Sandbox.{Attempt, Launcher, Worker}

  @first_key "sk-or-v1-" <> String.duplicate("5a", 32)

  setup do
    old = Application.get_env(:clay, :sandbox)
    key = Application.get_env(:clay, :session_signing_key)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      if old,
        do: Application.put_env(:clay, :sandbox, old),
        else: Application.delete_env(:clay, :sandbox)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    {state, config} = Clay.SandboxAPI.start()
    Application.put_env(:clay, :sandbox, config)
    {scope, project} = Clay.SandboxAPI.paid_project()
    %{state: state, config: config, scope: scope, project: project}
  end

  test "bootstrap decryption refuses a missing key and an unauthentic ciphertext" do
    {:ok, secret} = Clay.Sandbox.Bootstrap.issue()
    Application.delete_env(:clay, :session_signing_key)

    assert {:error, :bootstrap_key_unavailable} =
             Clay.Sandbox.Bootstrap.decrypt(secret.ciphertext)

    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    assert {:error, :bootstrap_key_unavailable} =
             Clay.Sandbox.Bootstrap.decrypt(secret.ciphertext)
  end

  test "recovery refuses an attempt admitted with another adapter", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    Application.put_env(:clay, :sandbox, %{ctx.config | adapter: :ecs})
    assert {:error, :adapter_changed} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).state == :admitted
    assert Agent.get(ctx.state, & &1.calls) == []
  end

  test "Docker lost launch reply, recovery and two stops create one task and terminal", ctx do
    Agent.update(ctx.state, &%{&1 | lost_reply: true})
    assert {:ok, attempt} = Launcher.speculative(ctx.scope, ctx.project)
    assert attempt.task_ids == []
    assert attempt.state == :admitted
    assert {:error, :docker_start} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).state == :launch_unknown
    assert :ok = Launcher.recover()
    assert {:ok, running} = Launcher.reconcile(attempt.id)
    assert running.state == :running
    assert {:ok, ^running} = Launcher.speculative(ctx.scope, ctx.project)
    assert map_size(Agent.get(ctx.state, & &1.tasks)) == 1

    assert {:ok, stopping} = Launcher.stop(attempt.id)
    assert stopping.terminal_at == nil
    assert {:ok, ^stopping} = Launcher.stop(attempt.id)
    assert {:ok, stopped} = Launcher.reconcile(attempt.id)
    assert stopped.state == :stopped
    assert {:ok, ^stopped} = Launcher.reconcile(attempt.id)
    assert terminal_count(attempt.id) == 1
    assert {:error, :speculative_debounce} = Launcher.speculative(ctx.scope, ctx.project)
  end

  test "stop failures and empty observations preserve stop intent and cannot relaunch", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    Agent.update(ctx.state, &%{&1 | stop_error: true})
    {:ok, stopping} = Launcher.stop(attempt.id)
    assert {:error, :docker_stop} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).stop_requested_at == stopping.stop_requested_at
    assert terminal_count(attempt.id) == 0
    Agent.update(ctx.state, &%{&1 | stop_error: false, hidden: true})
    assert {:error, :docker_observation} = Launcher.reconcile(attempt.id)
    assert terminal_count(attempt.id) == 0
    Agent.update(ctx.state, &%{&1 | hidden: false})
    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    assert count_calls(ctx.state, "/containers/create") == 1
  end

  test "stop acknowledgement is not terminal until observation reaches STOPPED", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    Agent.update(ctx.state, &%{&1 | delayed_stop: true})
    {:ok, _} = Launcher.stop(attempt.id)
    assert {:ok, %{state: :stopping, terminal_at: nil}} = Launcher.reconcile(attempt.id)
    assert terminal_count(attempt.id) == 0

    Agent.update(ctx.state, fn data ->
      %{
        data
        | tasks:
            Map.new(data.tasks, fn {id, task} ->
              {id, put_in(task, ["State", "Status"], "exited")}
            end)
      }
    end)

    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    assert terminal_count(attempt.id) == 1
  end

  test "bootstrap is single use, IP bound and revoked by stop", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    [task] = Agent.get(ctx.state, &Map.values(&1.tasks))

    token =
      task["Config"]["Env"]
      |> Enum.find(&String.starts_with?(&1, "CLAY_BOOTSTRAP_TOKEN="))
      |> String.replace_prefix("CLAY_BOOTSTRAP_TOKEN=", "")

    refute Jason.encode!(attempt.request) =~ token
    assert {:ok, result} = Launcher.exchange(token, "127.0.0.1")
    assert result.session_id == attempt.session_id
    assert {:error, :invalid_bootstrap} = Launcher.exchange(token, "127.0.0.1")
    assert {:ok, _} = Clay.Sessions.verify(result.capability, "127.0.0.1")
    assert {:error, :source_ip_mismatch} = Clay.Sessions.verify(result.capability, "127.0.0.2")
    Launcher.stop(attempt.id)
    assert {:error, :inactive_session} = Clay.Sessions.verify(result.capability, "127.0.0.1")
  end

  test "a connected OpenRouter key becomes the session payer, sealed to that session", ctx do
    key = "sk-or-v1-" <> String.duplicate("5a", 32)
    Req.Test.stub(Clay.Byo.OpenRouter, &Req.Test.json(&1, %{key: key}))
    {:ok, _} = Clay.Byo.connect(ctx.scope, "code", "verifier")

    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    assert {:ok, _} = Launcher.exchange(bootstrap(ctx.state), "127.0.0.1")

    session = Repo.get!(Clay.Sessions.Session, attempt.session_id)
    assert session.payer == :openrouter
    refute :binary.match(session.sealed_credential, key) != :nomatch
    assert {:ok, ^key} = Clay.Byo.Seal.open(session.sealed_credential, session.id)
  end

  test "an unreadable BYO key refuses the session rather than paying with Clay", ctx do
    Req.Test.stub(
      Clay.Byo.OpenRouter,
      &Req.Test.json(&1, %{key: "sk-or-v1-" <> String.duplicate("5a", 32)})
    )

    {:ok, _} = Clay.Byo.connect(ctx.scope, "code", "verifier")
    Repo.update_all(Clay.Byo.Credential, set: [wrapped_key: "tampered"])

    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:error, :byo_unavailable} = Launcher.reconcile(attempt.id)
    refute Repo.get(Clay.Sessions.Session, attempt.session_id)
    assert {:error, :invalid_bootstrap} = Launcher.exchange(bootstrap(ctx.state), "127.0.0.1")

    # The worker gave up and exited; the reconcile that sees it ends the
    # attempt and, the key readable again, still opens nothing.
    Agent.update(ctx.state, fn data ->
      %{
        data
        | tasks:
            Map.new(data.tasks, fn {id, task} ->
              {id, put_in(task, ["State", "Status"], "exited")}
            end)
      }
    end)

    Repo.delete_all(Clay.Byo.Credential)
    assert {:ok, %{terminal_at: %DateTime{}}} = Launcher.reconcile(attempt.id)
    refute Repo.get(Clay.Sessions.Session, attempt.session_id)
  end

  describe "a key change while the sandbox bootstraps" do
    setup ctx do
      previous = Application.fetch_env!(:clay, :byo_kms)
      on_exit(fn -> Application.put_env(:clay, :byo_kms, previous) end)

      Application.put_env(:clay, :byo_kms,
        adapter: Clay.Byo.Kms.Aws,
        key_id: "alias/clay-byo",
        region: "us-east-1",
        credentials: [access_key_id: "AKIDFIXTURE", secret_access_key: "fixture"],
        request_options: [plug: {Req.Test, Clay.Byo.Kms.Aws}]
      )

      stub_open_router(@first_key)
      kms_on_first_decrypt(fn -> :ok end)
      {:ok, _} = Clay.Byo.connect(ctx.scope, "code", "verifier")

      {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
      %{attempt: attempt}
    end

    # The launch opens the session, reading the key then.
    test "a disconnect after the key is read keeps it out of the new session", ctx do
      kms_on_first_decrypt(fn -> {:ok, :disconnected} = Clay.Byo.disconnect(ctx.scope) end)
      assert {:ok, _} = Launcher.reconcile(ctx.attempt.id)
      assert {:ok, _} = Launcher.exchange(bootstrap(ctx.state), "127.0.0.1")

      session = Repo.get!(Clay.Sessions.Session, ctx.attempt.session_id)
      assert session.payer == :clay
      assert session.sealed_credential == nil
    end

    test "a reconnect after the key is read seals the new key instead", ctx do
      second = "sk-or-v1-" <> String.duplicate("6b", 32)

      kms_on_first_decrypt(fn ->
        stub_open_router(second)
        {:ok, _} = Clay.Byo.connect(ctx.scope, "code", "verifier")
      end)

      assert {:ok, _} = Launcher.reconcile(ctx.attempt.id)
      assert {:ok, _} = Launcher.exchange(bootstrap(ctx.state), "127.0.0.1")
      session = Repo.get!(Clay.Sessions.Session, ctx.attempt.session_id)
      assert session.payer == :openrouter
      assert {:ok, ^second} = Clay.Byo.Seal.open(session.sealed_credential, session.id)
    end
  end

  test "free, expired, read-only and foreign accounts cannot launch", ctx do
    account = Repo.get!(Clay.Usage.Account, ctx.scope.tenant_id)

    for {attrs, reason} <- [
          {%{plan: :free}, :free_account},
          {%{concurrency_limit: 0}, :read_only},
          {%{period_end: DateTime.add(DateTime.utc_now(), -1)}, :read_only}
        ] do
      account |> Ecto.Changeset.change(attrs) |> Repo.update!()
      assert {:error, ^reason} = Launcher.speculative(ctx.scope, ctx.project)

      Repo.update!(
        Ecto.Changeset.change(
          Repo.get!(Clay.Usage.Account, account.tenant_id),
          Map.take(Map.from_struct(account), [:plan, :concurrency_limit, :period_end])
        )
      )
    end

    other = Scope.for_user(user_fixture())
    assert {:error, :forbidden} = Launcher.export(other, ctx.project)
    assert Repo.aggregate(Attempt, :count) == 0
    assert count_calls(ctx.state, "/containers/create") == 0
  end

  test "export selects its pinned profile and launches only on demand", ctx do
    digest = "sha256:" <> String.duplicate("b", 64)

    profile = %{
      ctx.config.profiles.export
      | image: "clay-export@" <> digest,
        image_digest: digest
    }

    Application.put_env(:clay, :sandbox, put_in(ctx.config, [:profiles, :export], profile))
    assert Repo.aggregate(Attempt, :count) == 0
    {:ok, attempt} = Launcher.export(ctx.scope, ctx.project)
    assert attempt.kind == :export
    assert attempt.request["Image"] == profile.image
    assert {:error, :session_inflight} = Launcher.speculative(ctx.scope, ctx.project)
    assert {:ok, %{state: :running}} = Launcher.reconcile(attempt.id)
  end

  test "idle deadline stops at ten minutes; activity cannot extend the one-hour lease", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert DateTime.diff(attempt.lease_expires_at, attempt.inserted_at) in [3599, 3600]
    {:ok, _} = Launcher.reconcile(attempt.id)
    before_idle = DateTime.add(attempt.last_activity_at, 599)
    assert {:ok, %{state: :running}} = Launcher.reconcile(attempt.id, before_idle)

    assert {:ok, %{state: :stopped}} =
             Launcher.reconcile(attempt.id, DateTime.add(attempt.last_activity_at, 600))

    assert {:error, :inactive_session} = Launcher.activity(attempt.id)
  end

  test "lease expires at equality despite recent activity", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    recent = DateTime.add(attempt.lease_expires_at, -1) |> Map.put(:microsecond, {0, 6})
    Repo.update!(Ecto.Changeset.change(attempt, last_activity_at: recent))
    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id, attempt.lease_expires_at)
  end

  test "runner activity resets idle time but leaves the lease pinned", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, running} = Launcher.reconcile(attempt.id)
    {:ok, bootstrap} = Clay.Sandbox.Bootstrap.decrypt(attempt.bootstrap_ciphertext)
    {:ok, _} = Launcher.exchange(bootstrap, "127.0.0.1")
    old = DateTime.add(DateTime.utc_now(), -601)
    Repo.update!(Ecto.Changeset.change(running, last_activity_at: old))
    assert {:ok, _} = Clay.Runner.command(attempt.session_id, "turn", %{"text" => "test"})
    assert {:ok, %{state: :running, lease_expires_at: lease}} = Launcher.reconcile(attempt.id)
    assert lease == attempt.lease_expires_at
  end

  test "stopped compute settles once from engine timestamps and frees the concurrency slot",
       ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    Launcher.stop(attempt.id)
    {:ok, _} = Launcher.reconcile(attempt.id)
    assert {:ok, :settled} = Launcher.settle_compute(attempt.id)
    assert {:ok, :settled} = Launcher.settle_compute(attempt.id)

    settlements =
      Clay.Usage.entries(ctx.scope.tenant_id) |> Enum.filter(&(&1["kind"] == "settle"))

    assert [%{"sandbox_seconds" => 60}] = settlements
    assert {:ok, fresh} = Launcher.design(ctx.scope, ctx.project)
    refute fresh.id == attempt.id
  end

  test "an unknown launch with empty discovery and stop intent remains unresolved", ctx do
    Agent.update(ctx.state, &%{&1 | lost_reply: true})
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    {:error, :docker_start} = Launcher.reconcile(attempt.id)
    Agent.update(ctx.state, &%{&1 | hidden: true})
    Launcher.stop(attempt.id)
    assert {:ok, %{state: :stopping, terminal_at: nil}} = Launcher.reconcile(attempt.id)
    assert terminal_count(attempt.id) == 0
    assert count_calls(ctx.state, "/containers/create") == 1
  end

  test "expired admission releases its hold and permits a new attempt", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)

    assert {:ok, %{state: :cancelled, terminal_at: terminal_at}} =
             Launcher.reconcile(attempt.id, attempt.lease_expires_at)

    assert terminal_at

    assert {:ok, %{state: :cancelled}} =
             Launcher.reconcile(attempt.id, DateTime.add(attempt.lease_expires_at, 86400))

    assert count_calls(ctx.state, "/containers/create") == 0
    assert terminal_count(attempt.id) == 0
    assert Decimal.equal?(Clay.Usage.balance(ctx.scope.tenant_id), 750)
    assert {:ok, fresh} = Launcher.design(ctx.scope, ctx.project)
    refute fresh.id == attempt.id
  end

  test "immediate cancellation is idempotent and closes admission without STOPPED evidence",
       ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:ok, cancelled} = Launcher.stop(attempt.id)
    assert cancelled.state == :cancelled
    assert {:ok, ^cancelled} = Launcher.stop(attempt.id)
    assert {:ok, :settled} = Launcher.settle_compute(attempt.id)
    assert terminal_count(attempt.id) == 0
    assert Decimal.equal?(Clay.Usage.balance(ctx.scope.tenant_id), 750)
    assert {:ok, fresh} = Launcher.export(ctx.scope, ctx.project)
    refute fresh.id == attempt.id
  end

  test "recovery cancels old taskless stop intent only when dispatch was never authorized", ctx do
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)

    Repo.update!(
      Ecto.Changeset.change(attempt, state: :stopping, stop_requested_at: DateTime.utc_now())
    )

    assert {:ok, %{state: :cancelled}} = Launcher.reconcile(attempt.id)
    assert Decimal.equal?(Clay.Usage.balance(ctx.scope.tenant_id), 750)
    assert count_calls(ctx.state, "/containers/create") == 0
  end

  test "compute admission leaves model credit reservations available under the session ceiling" do
    for credits <- [20, 750] do
      {scope, project} = Clay.SandboxAPI.paid_project(credits)
      {:ok, attempt} = Launcher.design(scope, project)
      assert {:ok, _} = Launcher.reconcile(attempt.id)
      {:ok, bootstrap} = Clay.Sandbox.Bootstrap.decrypt(attempt.bootstrap_ciphertext)
      assert {:ok, _} = Launcher.exchange(bootstrap, "127.0.0.1")

      compute = Decimal.new("2.591925")
      assert Decimal.equal?(Clay.Usage.balance(scope.tenant_id), Decimal.sub(credits, compute))
      reservation_id = Ecto.UUID.generate()
      assert {:ok, _} = Clay.Usage.reserve(scope.tenant_id, attempt.session_id, reservation_id, 1)

      assert {:error, :session_ceiling} =
               Clay.Usage.reserve(scope.tenant_id, attempt.session_id, Ecto.UUID.generate(), 75)

      assert {:ok, _} = Clay.Usage.settle(scope.tenant_id, reservation_id, 1)
      assert {:ok, _} = Launcher.stop(attempt.id)
      assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
      assert {:ok, :settled} = Launcher.settle_compute(attempt.id)
    end
  end

  test "a trial account designs in one project only", ctx do
    # Paying accounts set the daily breaker threshold that trial admission needs.
    Clay.SandboxAPI.paid_project()
    now = DateTime.utc_now()

    {:ok, _} =
      Clay.Usage.configure_account(ctx.scope.tenant_id, :trial, now, DateTime.add(now, 14, :day))

    # Bypass Projects.create/3's project cap to test Launcher.design/2's own admission check.
    second =
      Repo.insert!(%Clay.Projects.Record{
        tenant_id: ctx.scope.tenant_id,
        slug: "second",
        dir: ctx.project.dir <> "-second"
      })

    second = %Clay.Project{
      id: second.id,
      tenant_id: second.tenant_id,
      slug: "second",
      dir: second.dir
    }

    assert {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:error, :project_cap} = Launcher.design(ctx.scope, second)
    assert {:ok, ^attempt} = Launcher.design(ctx.scope, ctx.project)
    assert Repo.aggregate(Attempt, :count) == 1
  end

  test "credit packs can renew their quota period during admission", ctx do
    now = DateTime.utc_now()

    {:ok, _} =
      Clay.Usage.configure_account(
        ctx.scope.tenant_id,
        :credits,
        DateTime.shift(now, month: -1),
        DateTime.add(now, -1)
      )

    assert {:ok, _} = Launcher.speculative(ctx.scope, ctx.project)
  end

  test "recovery frees admission when a model reservation settles after stopped compute", ctx do
    now = DateTime.utc_now()

    assert {:ok, account} =
             Clay.Usage.configure_account(
               ctx.scope.tenant_id,
               :credits,
               now,
               DateTime.shift(now, month: 1)
             )

    assert account.concurrency_limit == 1
    assert {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:ok, _} = Launcher.reconcile(attempt.id)
    {:ok, bootstrap} = Clay.Sandbox.Bootstrap.decrypt(attempt.bootstrap_ciphertext)
    assert {:ok, _} = Launcher.exchange(bootstrap, "127.0.0.1")
    model_reservation = Ecto.UUID.generate()

    assert {:ok, _} =
             Clay.Usage.reserve(ctx.scope.tenant_id, attempt.session_id, model_reservation, 1)

    assert {:ok, _} = Launcher.stop(attempt.id)
    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    job = %Oban.Job{args: %{"attempt_id" => attempt.id}}
    assert {:snooze, 60} = Worker.perform(job)
    assert {:snooze, 60} = Worker.perform(job)

    assert Repo.one(
             from r in "usage_reservations",
               where: r.id == ^Ecto.UUID.dump!(attempt.reservation_id),
               select: r.state
           ) == "settled"

    assert {:error, :concurrency_cap} = Launcher.design(ctx.scope, ctx.project)

    jobs =
      from j in Oban.Job,
        where: j.worker == "Clay.Sandbox.Worker" and j.args == ^job.args

    assert {1, _} = Repo.delete_all(jobs)
    assert :ok = Launcher.recover()
    assert Repo.exists?(jobs)

    assert {:ok, _} = Clay.Usage.settle(ctx.scope.tenant_id, model_reservation, 1)
    assert {1, _} = Repo.delete_all(jobs)
    assert :ok = Launcher.recover()
    assert Repo.exists?(jobs)
    assert :ok = Worker.perform(job)
    assert :ok = Worker.perform(job)

    settlements =
      Clay.Usage.entries(ctx.scope.tenant_id) |> Enum.filter(&(&1["kind"] == "settle"))

    assert length(settlements) == 2
    assert terminal_count(attempt.id) == 1
    assert {1, _} = Repo.delete_all(jobs)
    assert :ok = Launcher.recover()
    refute Repo.exists?(jobs)
    assert {:ok, fresh} = Launcher.design(ctx.scope, ctx.project)
    refute fresh.id == attempt.id
  end

  defp stub_open_router(key),
    do: Req.Test.stub(Clay.Byo.OpenRouter, &Req.Test.json(&1, %{key: key}))

  # Runs `change` inside the first KMS Decrypt, the window between the launcher
  # reading the tenant's key and opening the session.
  defp kms_on_first_decrypt(change) do
    data_key = :crypto.hash(:sha256, "fixture data key")
    pending = :atomics.new(1, [])

    Req.Test.stub(Clay.Byo.Kms.Aws, fn conn ->
      if Plug.Conn.get_req_header(conn, "x-amz-target") == ["TrentService.Decrypt"] and
           :atomics.exchange(pending, 1, 1) == 0,
         do: change.()

      Req.Test.json(conn, %{
        "Plaintext" => Base.encode64(data_key),
        "CiphertextBlob" => Base.encode64("wrapped"),
        "KeyId" => "arn:aws:kms:us-east-1:000000000000:key/fixture"
      })
    end)
  end

  defp bootstrap(state) do
    [task] = Agent.get(state, &Map.values(&1.tasks))

    task["Config"]["Env"]
    |> Enum.find(&String.starts_with?(&1, "CLAY_BOOTSTRAP_TOKEN="))
    |> String.replace_prefix("CLAY_BOOTSTRAP_TOKEN=", "")
  end

  defp terminal_count(id),
    do:
      Repo.one(
        from t in "sandbox_terminals",
          where: t.attempt_id == ^Ecto.UUID.dump!(id),
          select: count()
      )

  defp count_calls(state, action),
    do: Agent.get(state, &Enum.count(&1.calls, fn {name, _} -> name == action end))

  test "missing account, sandbox profile and pinned image refuse admission", ctx do
    Application.delete_env(:clay, :sandbox)
    assert {:error, :sandbox_unconfigured} = Launcher.design(ctx.scope, ctx.project)
    Application.put_env(:clay, :sandbox, %{ctx.config | profiles: %{}})
    assert {:error, :profile_unconfigured} = Launcher.design(ctx.scope, ctx.project)
    bad = put_in(ctx.config, [:profiles, :design, :image], "clay:latest")
    Application.put_env(:clay, :sandbox, bad)
    assert {:error, :unpinned_image} = Launcher.design(ctx.scope, ctx.project)
    Application.put_env(:clay, :sandbox, ctx.config)
    scope = Clay.AccountsFixtures.user_scope_fixture()
    {:ok, project} = Clay.Projects.create(scope, "No account", workspace: ctx.project.dir)
    assert {:error, :account_not_found} = Launcher.design(scope, project)
  end

  test "an exhausted dispatch budget refuses before launching and keeps the attempt recoverable",
       ctx do
    Application.put_env(:clay, :sandbox, Map.put(ctx.config, :dispatch_timeout, 0))
    {:ok, attempt} = Launcher.design(ctx.scope, ctx.project)
    assert {:error, :dispatch_timeout} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).terminal_at == nil
    assert count_calls(ctx.state, "/containers/create") == 0
    Application.put_env(:clay, :sandbox, ctx.config)
    assert {:ok, %{state: :running}} = Launcher.reconcile(attempt.id)
  end
end
