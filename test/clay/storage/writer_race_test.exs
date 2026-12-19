defmodule Clay.Storage.WriterRaceTest do
  # shared: committed checkpoint rows accessed through unboxed connections
  use Clay.TestCase, async: false
  @moduletag area: :storage
  import Ecto.Query
  import Clay.StorageFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias Clay.Storage.Checkpoints
  @moduletag :tmp_dir

  test "simultaneous writers on independent database connections yield one lease", %{
    tmp_dir: directory
  } do
    {actor, project} = Sandbox.unboxed_run(Clay.Repo, fn -> project_fixture(directory) end)

    on_exit(fn ->
      Sandbox.unboxed_run(Clay.Repo, fn ->
        Clay.Repo.delete_all(from p in Clay.Projects.Record, where: p.id == ^project.id)
        Clay.Repo.delete_all(from u in Clay.Accounts.User, where: u.id == ^actor.user.id)

        Clay.Repo.delete_all(
          from t in "tenants", where: t.id == type(^actor.tenant_id, Ecto.UUID)
        )
      end)
    end)

    supervisor = start_supervised!(Task.Supervisor)
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(parent, {:ready, self()})

          receive do
            :acquire ->
              Sandbox.unboxed_run(Clay.Repo, fn ->
                Checkpoints.acquire(actor, project, Ecto.UUID.generate())
              end)
          end
        end)
      end

    assert_receive {:ready, first}, to_timeout(second: 5)
    assert_receive {:ready, second}, to_timeout(second: 5)
    send(first, :acquire)
    send(second, :acquire)
    results = Enum.map(tasks, &Task.await(&1, to_timeout(second: 10)))
    assert Enum.count(results, &match?({:ok, %{token: _}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :writer_conflict})) == 1
  end
end
