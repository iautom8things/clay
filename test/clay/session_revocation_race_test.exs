defmodule Clay.SessionRevocationRaceTest do
  # shared: committed session rows used by unboxed racing transactions
  use Clay.DataCase, async: false
  @moduletag area: :runner

  alias Clay.Accounts
  alias Clay.Accounts.{Tenant, User}
  alias Ecto.Adapters.SQL.Sandbox

  test "concurrent logout and reissue leave no usable credential" do
    user =
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, user} = Accounts.register_user(%{email: Clay.AccountsFixtures.unique_user_email()})
        user
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete!(Repo.get!(User, user.id))
        Repo.delete!(Repo.get!(Tenant, user.tenant_id))
      end)
    end)

    original = Sandbox.unboxed_run(Repo, fn -> Accounts.generate_user_session_token(user) end)
    supervisor = start_supervised!(Task.Supervisor)
    parent = self()

    tasks =
      for operation <- [&Accounts.reissue_user_session_token/1, &Accounts.revoke_user_session/1] do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(parent, {:ready, self()})
          receive do: (:go -> Sandbox.unboxed_run(Repo, fn -> operation.(original) end))
        end)
      end

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 1000
    end

    Enum.each(tasks, &send(&1.pid, :go))
    [reissue, {:ok, _revoked}] = Enum.map(tasks, &Task.await(&1, 5000))

    Sandbox.unboxed_run(Repo, fn ->
      refute Accounts.get_user_by_session_token(original)

      case reissue do
        {:ok, replacement} -> refute Accounts.get_user_by_session_token(replacement)
        {:error, :not_found} -> :ok
      end
    end)
  end
end
