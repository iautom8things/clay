Application.put_env(
  :clay,
  Clay.Repo,
  Application.fetch_env!(:clay, Clay.Repo)
  |> Keyword.put(:pool, DBConnection.ConnectionPool)
  |> Keyword.put(:timeout, 2_000)
)

Application.put_env(
  :clay,
  Oban,
  Keyword.put(Application.fetch_env!(:clay, Oban), :testing, :manual)
)

Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))
digest = "sha256:" <> String.duplicate("a", 64)
profile = %{image: "clay-test@" <> digest, image_digest: digest}

Application.put_env(:clay, :sandbox, %{
  adapter: :docker,
  receive_timeout: 3_000,
  endpoint: "http://127.0.0.1:9",
  profiles: %{design: profile, export: profile}
})

Mix.Task.run("ecto.create", ["--quiet", "--no-compile"])
Mix.Task.run("ecto.migrate", ["--quiet", "--no-compile"])
{:ok, _} = Application.ensure_all_started(:clay)
:ok = Clay.RuntimeRecovery.await()
Logger.configure(level: :warning)

ExUnit.start(autorun: false)

defmodule Clay.KillSwitchRestartProbe do
  # shared: application config sandbox, session_signing_key, Clay.Repo, Oban is global
  use ExUnit.Case, async: false
  alias Clay.{Accounts, KillSwitch, Repo, Sessions}
  alias Clay.Accounts.Scope
  alias Clay.Sandbox.{Attempt, Launcher}
  import Ecto.Query

  test "admission and dispatch races are contained across restart" do
    {:ok, admin} = Accounts.set_user_role(Clay.AccountsFixtures.user_fixture(), :admin)
    admin = Scope.for_user(admin)
    {scope, project} = Clay.SandboxAPI.paid_project()
    {:ok, attempt} = Clay.Sandbox.Launcher.design(scope, project)

    Clay.Repo.delete_all(
      from job in Oban.Job,
        where:
          job.worker == "Clay.Sandbox.Worker" and
            fragment("?->>'attempt_id'", job.args) == ^attempt.id
    )

    :ok = Application.stop(:clay)
    {:ok, _} = Application.ensure_all_started(:clay)
    :ok = Clay.RuntimeRecovery.await()

    true =
      Clay.Repo.exists?(
        from job in Oban.Job,
          where:
            job.worker == "Clay.Sandbox.Worker" and
              fragment("?->>'attempt_id'", job.args) == ^attempt.id
      )

    %{state: :admitted, launched_at: nil} = Clay.Repo.get!(Clay.Sandbox.Attempt, attempt.id)
    {:ok, %{state: :cancelled}} = Clay.Sandbox.Launcher.stop(attempt.id)

    IO.puts("SANDBOX RESTART VERIFIED")
    owner = self()

    admission =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        Repo.transaction(fn ->
          :ok = KillSwitch.admit!()
          send(owner, {:admission_locked, self()})
          receive do: (:commit -> :ok)
          {:ok, attempt} = Launcher.design(scope, project)
          session = Clay.RunnerFixtures.session_fixture()
          {attempt, session}
        end)
      end)

    assert_receive {:admission_locked, pid}, to_timeout(second: 5)
    activation = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> KillSwitch.activate(admin) end)
    assert Task.yield(activation, to_timeout(millisecond: 20)) == nil
    send(pid, :commit)
    assert {:ok, {attempt, session}} = Task.await(admission, to_timeout(second: 10))
    assert {:ok, %{pending_attempts: []}} = Task.await(activation, to_timeout(second: 10))
    assert Repo.get!(Attempt, attempt.id).state == :cancelled
    assert Repo.get!(Clay.Sessions.Session, session.id).state == :inactive
    assert {:error, :admission_disabled} = Launcher.export(scope, project)
    assert {:error, :admission_disabled} = Sessions.create(%{})

    {:ok, _} = KillSwitch.resume(admin)

    api_state =
      start_supervised!(
        {Agent,
         fn ->
           %{
             tasks: %{},
             calls: [],
             lost_reply: false,
             hidden: false,
             stop_error: false,
             delayed_stop: false,
             start_gate: owner
           }
         end}
      )

    api =
      start_supervised!({Bandit, plug: {Clay.SandboxAPI, api_state}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(api)
    config = Application.fetch_env!(:clay, :sandbox)
    Application.put_env(:clay, :sandbox, %{config | endpoint: "http://127.0.0.1:#{port}"})
    {:ok, dispatching} = Launcher.design(scope, project)

    dispatch =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn -> Launcher.reconcile(dispatching.id) end)

    assert_receive {:dispatch_waiting, request}, to_timeout(second: 5)
    activation = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> KillSwitch.activate(admin) end)
    assert Task.yield(activation, to_timeout(millisecond: 20)) == nil
    send(request, :continue)
    assert {:ok, _} = Task.await(dispatch, to_timeout(second: 10))
    assert {:ok, %{pending_attempts: []}} = Task.await(activation, to_timeout(second: 10))
    assert Repo.get!(Attempt, dispatching.id).state == :stopped

    assert Agent.get(
             api_state,
             &Enum.all?(&1.tasks, fn {_, task} -> task["State"]["Status"] == "exited" end)
           )

    assert Agent.get(
             api_state,
             &Enum.count(&1.calls, fn {path, _} -> String.ends_with?(path, "/start") end)
           ) == 1

    assert {:ok, %{state: :stopped}} = Launcher.reconcile(dispatching.id)
    Agent.update(api_state, &Map.delete(&1, :start_gate))
    assert {:ok, _} = KillSwitch.resume(admin)
    verify_slow_dispatch(admin, api_state, config)
    verify_expired_dispatch(admin, api_state, config)
    Application.put_env(:clay, :sandbox, config)

    # Retain an uncertain launch to prove recovery requeues stops rather than launches.
    {:ok, _} = KillSwitch.resume(admin)
    {:ok, uncertain} = Launcher.export(scope, project)

    Repo.update!(
      Ecto.Changeset.change(uncertain, launched_at: DateTime.utc_now(), state: :launch_unknown)
    )

    assert {:ok, %{pending_attempts: [id]}} = KillSwitch.activate(admin)
    assert id == uncertain.id
    import Ecto.Query
    Repo.delete_all(from j in Oban.Job, where: j.worker == "Clay.Sandbox.Worker")

    :ok = Application.stop(:clay)
    {:ok, _} = Application.ensure_all_started(:clay)
    :ok = Clay.RuntimeRecovery.await()
    assert {:ok, %{admission_disabled: true, pending_attempts: [^id]}} = KillSwitch.status(admin)
    assert {:error, :admission_disabled} = Launcher.design(scope, project)
    assert {:error, :admission_disabled} = Sessions.create(%{})
    assert {:error, :admission_disabled} = Sessions.set_state(session.id, :active)
    assert {:error, :tasks_pending} = KillSwitch.resume(admin)
    assert Repo.get!(Attempt, id).stop_requested_at

    assert Repo.exists?(
             from j in Oban.Job,
               where: j.worker == "Clay.Sandbox.Worker" and j.args == ^%{"attempt_id" => id}
           )

    IO.puts("KILL SWITCH RACE AND RESTART VERIFIED")
  end

  defp verify_slow_dispatch(admin, state, config) do
    gated_api(state, config, :request)
    {scope, project} = Clay.SandboxAPI.paid_project()
    session = Clay.RunnerFixtures.session_fixture()
    {:ok, token} = Sessions.mint(session.id)
    {:ok, attempt} = Launcher.design(scope, project)

    dispatch =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn -> Launcher.reconcile(attempt.id) end)

    assert_receive {:dispatch_held, "/containers/create", create}, to_timeout(second: 5)
    Process.send_after(create, :continue, 1_500)
    started = System.monotonic_time(:millisecond)
    activation = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> KillSwitch.activate(admin) end)
    assert_receive {:dispatch_held, path, start}, to_timeout(second: 10)
    assert String.ends_with?(path, "/start")
    Process.send_after(start, :continue, 1_500)

    assert {:ok, _} = Task.await(dispatch, to_timeout(second: 20))

    assert {:ok, %{admission_disabled: true, pending_attempts: []}} =
             Task.await(activation, to_timeout(second: 20))

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 3_000
    assert elapsed < to_timeout(second: 60)
    assert Repo.get!(Attempt, attempt.id).stop_requested_at
    assert Repo.get!(Attempt, attempt.id).state == :stopped
    assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
    assert {:error, :admission_disabled} = Launcher.export(scope, project)
    assert_tasks_stopped(state)
    assert {:ok, _} = KillSwitch.resume(admin)
    stop_supervised!(:dispatch_gate)
    IO.puts("SLOW DISPATCH CONTAINED IN #{elapsed} MS")
  end

  defp verify_expired_dispatch(admin, state, config) do
    gated_api(state, config, :reply)
    {scope, project} = Clay.SandboxAPI.paid_project()
    session = Clay.RunnerFixtures.session_fixture()
    {:ok, token} = Sessions.mint(session.id)
    {:ok, attempt} = Launcher.export(scope, project)

    dispatch =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        try do
          Repo.checkout(fn -> Launcher.reconcile(attempt.id) end, timeout: to_timeout(second: 1))
        rescue
          error in DBConnection.ConnectionError -> {:expired, error}
        end
      end)

    assert_receive {:dispatch_held, path, start}, to_timeout(second: 5)
    assert String.ends_with?(path, "/start")

    assert Agent.get(
             state,
             &Enum.any?(&1.tasks, fn {_, t} -> t["State"]["Status"] == "running" end)
           )

    started = System.monotonic_time(:millisecond)
    activation = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> KillSwitch.activate(admin) end)

    assert {:ok, %{admission_disabled: true, pending_attempts: []}} =
             Task.await(activation, to_timeout(second: 10))

    assert System.monotonic_time(:millisecond) - started < to_timeout(second: 60)
    assert Repo.get!(Attempt, attempt.id).stop_requested_at
    assert Repo.get!(Attempt, attempt.id).state == :stopped
    assert {:error, :inactive_session} = Sessions.verify(token, "127.0.0.1")
    assert_tasks_stopped(state)
    send(start, :continue)

    assert {:expired, %DBConnection.ConnectionError{}} =
             Task.await(dispatch, to_timeout(second: 5))

    assert {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)
    assert {:error, :admission_disabled} = Sessions.create(%{})
    assert {:ok, _} = KillSwitch.resume(admin)
    stop_supervised!(:dispatch_gate)
    IO.puts("EXPIRED DISPATCH TRANSACTION CONTAINED")
  end

  defp gated_api(state, config, phase) do
    server =
      start_supervised!(
        {Bandit,
         plug: {Clay.SandboxDispatchGate, {state, self(), phase}}, port: 0, ip: {127, 0, 0, 1}},
        id: :dispatch_gate
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:clay, :sandbox, %{config | endpoint: "http://127.0.0.1:#{port}"})
  end

  defp assert_tasks_stopped(state) do
    assert Agent.get(
             state,
             &Enum.all?(&1.tasks, fn {_, t} -> t["State"]["Status"] == "exited" end)
           )
  end
end

try do
  %{failures: 0} = ExUnit.run()
after
  Application.stop(:clay)
  Mix.Task.run("ecto.drop", ["--quiet", "--no-compile"])
end
