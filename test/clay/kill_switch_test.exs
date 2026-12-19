defmodule Clay.KillSwitchTest do
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  import Clay.AccountsFixtures
  alias Clay.{Accounts, KillSwitch, Sessions}
  alias Clay.Accounts.Scope
  alias Clay.Sandbox.{Attempt, Launcher, Worker}

  setup tags do
    previous =
      for key <- [:sandbox, :session_signing_key],
          into: %{},
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))
    {state, config} = Clay.SandboxAPI.start(tags[:sandbox_adapter] || :docker)
    Application.put_env(:clay, :sandbox, config)
    {:ok, admin} = Accounts.set_user_role(user_fixture(), :admin)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    %{state: state, config: config, admin: Scope.for_user(admin)}
  end

  test "one action stops tasks across tenants and refuses every admission path within 60 seconds",
       ctx do
    sessions = for _ <- 1..3, do: running_session()
    {scope, project} = Clay.SandboxAPI.paid_project()
    {:ok, admitted} = Launcher.export(scope, project)
    started = System.monotonic_time(:millisecond)

    assert {:ok, report} = KillSwitch.activate(ctx.admin)
    assert report.admission_disabled
    assert report.activated_by == ctx.admin.user.id
    assert report.activated_at
    assert report.pending_attempts == []
    assert System.monotonic_time(:millisecond) - started < to_timeout(second: 60)

    for {attempt, token} <- sessions do
      assert Repo.get!(Attempt, attempt.id).state == :stopped
      assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
      assert {:error, :inactive_session} = Clay.Runner.session_state(Repo, attempt.session_id)

      assert {:error, :inactive_session} =
               Clay.Runner.command(attempt.session_id, "turn", %{"text" => "go"})

      assert {:error, :admission_disabled} = Sessions.set_state(attempt.session_id, :active)
    end

    assert Repo.get!(Attempt, admitted.id).state == :cancelled
    assert Repo.aggregate("sandbox_terminals", :count) == 3

    assert Agent.get(
             ctx.state,
             &Enum.all?(&1.tasks, fn {_, t} -> t["State"]["Status"] == "exited" end)
           )

    for kind <- [:design, :export, :speculative] do
      assert {:error, :admission_disabled} = apply(Launcher, kind, [scope, project])
    end

    assert {:error, :admission_disabled} = Launcher.exchange("old-bootstrap", "127.0.0.1")
    assert {:error, :admission_disabled} = Sessions.create(%{})
    assert {:ok, repeated} = KillSwitch.activate(ctx.admin)
    assert repeated == report
    assert Repo.aggregate("sandbox_terminals", :count) == 3
  end

  test "cast active states cannot revive a revoked capability while admission is closed", ctx do
    session = Clay.RunnerFixtures.session_fixture()
    assert {:ok, token} = Sessions.mint(session.id)

    for state <- [:active, "active"] do
      assert {:ok, %{state: :inactive}} = Sessions.set_state(session.id, :inactive)
      assert {:ok, %{state: :active}} = Sessions.set_state(session.id, state)
      assert {:ok, _} = Sessions.verify(token, "127.0.0.1")
    end

    assert {:ok, %{admission_disabled: true}} = KillSwitch.activate(ctx.admin)

    for state <- [:active, "active"] do
      assert {:error, :admission_disabled} = Sessions.set_state(session.id, state)
      assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
      assert Repo.get!(Clay.Sessions.Session, session.id).state == :inactive
    end

    assert {:ok, %{admission_disabled: true}} = KillSwitch.status(ctx.admin)
    assert {:ok, %{admission_disabled: false}} = KillSwitch.resume(ctx.admin)
    assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
  end

  test "lost launch replies are discovered and stopped without another launch", ctx do
    {scope, project} = Clay.SandboxAPI.paid_project()
    {:ok, attempt} = Launcher.design(scope, project)
    Agent.update(ctx.state, &%{&1 | lost_reply: true})
    assert {:error, :docker_start} = Launcher.reconcile(attempt.id)
    assert Repo.get!(Attempt, attempt.id).task_ids == []
    assert {:ok, %{pending_attempts: []}} = KillSwitch.activate(ctx.admin)
    assert Repo.get!(Attempt, attempt.id).state == :stopped

    assert Agent.get(ctx.state, &Enum.count(&1.calls, fn {p, _} -> p == "/containers/create" end)) ==
             1
  end

  @tag sandbox_adapter: :ecs
  test "the ECS adapter sends StopTask for every tenant through its HTTP boundary", ctx do
    attempts =
      for _ <- 1..2 do
        {scope, project} = Clay.SandboxAPI.paid_project()
        {:ok, attempt} = Launcher.design(scope, project)
        {:ok, _} = Launcher.reconcile(attempt.id)
        attempt
      end

    assert {:ok, %{pending_attempts: []}} = KillSwitch.activate(ctx.admin)

    assert Agent.get(
             ctx.state,
             &Enum.all?(&1.tasks, fn {_, t} -> t["lastStatus"] == "STOPPED" end)
           )

    for attempt <- attempts, do: assert(Repo.get!(Attempt, attempt.id).state == :stopped)
  end

  test "stop failures keep revocation and durable intent while workers retry", ctx do
    {attempt, token} = running_session()
    Agent.update(ctx.state, &%{&1 | stop_error: true})

    assert {:ok, %{pending_attempts: [id]}} = KillSwitch.activate(ctx.admin)
    assert id == attempt.id
    assert Repo.get!(Attempt, id).stop_requested_at
    assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
    assert {:error, :tasks_pending} = KillSwitch.resume(ctx.admin)
    assert Repo.aggregate("sandbox_terminals", :count) == 0

    assert Repo.exists?(
             from j in Oban.Job,
               where: j.worker == "Clay.Sandbox.Worker" and j.args == ^%{"attempt_id" => id}
           )

    Agent.update(ctx.state, &%{&1 | stop_error: false})
    assert :ok = Worker.perform(%Oban.Job{args: %{"attempt_id" => id}})
    assert {:ok, %{pending_attempts: [], admission_disabled: true}} = KillSwitch.status(ctx.admin)
    assert {:ok, %{admission_disabled: false}} = KillSwitch.resume(ctx.admin)
    assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
    {scope, project} = Clay.SandboxAPI.paid_project()
    assert {:ok, _} = Launcher.design(scope, project)
  end

  test "stop acknowledgement without STOPPED evidence remains pending", ctx do
    {attempt, _} = running_session()
    Agent.update(ctx.state, &%{&1 | delayed_stop: true})
    assert {:ok, %{pending_attempts: [id]}} = KillSwitch.activate(ctx.admin)
    assert id == attempt.id
    assert Repo.get!(Attempt, id).terminal_at == nil
    assert {:error, :tasks_pending} = KillSwitch.resume(ctx.admin)
  end

  test "missing adapter configuration cannot roll back containment", ctx do
    {attempt, token} = running_session()
    Application.delete_env(:clay, :sandbox)
    assert {:ok, %{pending_attempts: [id]}} = KillSwitch.activate(ctx.admin)
    assert id == attempt.id
    assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
    Application.put_env(:clay, :sandbox, ctx.config)
    assert {:ok, %{pending_attempts: []}} = KillSwitch.activate(ctx.admin)
  end

  test "only a currently active database admin can activate, resume or inspect", ctx do
    member = Scope.for_user(user_fixture())

    for scope <- [nil, member] do
      assert {:error, :forbidden} = KillSwitch.activate(scope)
      assert {:error, :forbidden} = KillSwitch.resume(scope)
      assert {:error, :forbidden} = KillSwitch.status(scope)
    end

    {:ok, _} = Accounts.set_user_role(ctx.admin.user, :member)
    assert {:error, :forbidden} = KillSwitch.activate(ctx.admin)
    assert {:error, :forbidden} = KillSwitch.resume(ctx.admin)
    assert {:error, :forbidden} = KillSwitch.status(ctx.admin)
  end

  defp running_session do
    {scope, project} = Clay.SandboxAPI.paid_project()
    {:ok, attempt} = Launcher.design(scope, project)
    {:ok, _} = Launcher.reconcile(attempt.id)
    {:ok, bootstrap} = Clay.Sandbox.Bootstrap.decrypt(attempt.bootstrap_ciphertext)
    {:ok, %{capability: token}} = Launcher.exchange(bootstrap, "127.0.0.1")
    {attempt, token}
  end
end
