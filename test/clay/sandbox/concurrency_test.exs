defmodule Clay.Sandbox.ConcurrencyTest do
  # shared: application config sandbox, session_signing_key is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  alias Ecto.Adapters.SQL.Sandbox
  alias Clay.Sandbox.{Attempt, Launcher}

  test "independent database connections admit and terminalize one attempt under races" do
    {state, config} = Clay.SandboxAPI.start()
    old = Application.get_env(:clay, :sandbox)
    key = Application.get_env(:clay, :session_signing_key)
    Application.put_env(:clay, :sandbox, config)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    original_days =
      Sandbox.unboxed_run(Repo, fn -> Repo.query!("SELECT day FROM usage_breaker_days").rows end)

    {scope, project} = Sandbox.unboxed_run(Repo, &Clay.SandboxAPI.paid_project/0)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        tenant = Ecto.UUID.dump!(scope.tenant_id)

        Repo.query!(
          "DELETE FROM oban_jobs WHERE worker = 'Clay.Sandbox.Worker' AND args->>'attempt_id' IN (SELECT id::text FROM sandbox_attempts WHERE tenant_id = $1)",
          [tenant]
        )

        Repo.query!(
          "DELETE FROM sandbox_terminals WHERE attempt_id IN (SELECT id FROM sandbox_attempts WHERE tenant_id = $1)",
          [tenant]
        )

        Repo.delete_all(from a in Attempt, where: a.tenant_id == ^scope.tenant_id)
        Repo.query!("DELETE FROM sessions WHERE tenant_id = $1", [tenant])
        Repo.query!("DELETE FROM ledger_entries WHERE tenant_id = $1", [tenant])

        Repo.query!(
          "DELETE FROM usage_allocations WHERE reservation_id IN (SELECT id FROM usage_reservations WHERE tenant_id = $1)",
          [tenant]
        )

        for table <- ~w(usage_reservations usage_sessions usage_grants usage_accounts projects) do
          Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [tenant])
        end

        Repo.delete!(Repo.get!(Clay.Accounts.User, scope.user.id))
        Repo.delete!(Repo.get!(Clay.Accounts.Tenant, scope.tenant_id))
        days = Repo.query!("SELECT day FROM usage_breaker_days").rows

        for [day] <- days -- original_days do
          Repo.query!(
            "DELETE FROM oban_jobs WHERE worker = 'Clay.Usage.BreakerPage' AND args->>'day' = $1",
            [Date.to_iso8601(day)]
          )

          Repo.query!("DELETE FROM usage_breaker_days WHERE day = $1", [day])
        end
      end)

      if old,
        do: Application.put_env(:clay, :sandbox, old),
        else: Application.delete_env(:clay, :sandbox)

      if key,
        do: Application.put_env(:clay, :session_signing_key, key),
        else: Application.delete_env(:clay, :session_signing_key)
    end)

    supervisor = start_supervised!(Task.Supervisor)
    results = race(supervisor, fn -> Launcher.speculative(scope, project) end)
    assert Enum.all?(results, &match?({:ok, _}, &1))
    ids = Enum.map(results, fn {:ok, attempt} -> attempt.id end) |> Enum.uniq()
    assert [id] = ids
    assert Enum.all?(race(supervisor, fn -> Launcher.reconcile(id) end), &match?({:ok, _}, &1))
    assert map_size(Agent.get(state, & &1.tasks)) == 1

    assert Enum.all?(
             race(supervisor, fn -> Launcher.stop(id) end),
             &match?({:ok, %{terminal_at: nil}}, &1)
           )

    assert Enum.all?(
             race(supervisor, fn -> Launcher.reconcile(id) end),
             &match?({:ok, %{state: :stopped}}, &1)
           )

    Sandbox.unboxed_run(Repo, fn -> assert Repo.aggregate("sandbox_terminals", :count) == 1 end)
  end

  defp race(supervisor, fun) do
    parent = self()

    tasks =
      for _ <- 1..4 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(parent, {:ready, self()})
          receive do: (:go -> Sandbox.unboxed_run(Repo, fun))
        end)
      end

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 1000
    end

    Enum.each(tasks, &send(&1.pid, :go))
    Enum.map(tasks, &Task.await(&1, to_timeout(second: 15)))
  end
end
