defmodule Clay.RepoTest do
  use Clay.DataCase, async: true
  @moduletag area: :runner

  use Oban.Testing, repo: Clay.Repo

  alias Clay.Test.DatabaseWorker

  test "the application starts a Postgres repo and Oban on that repo" do
    assert %{rows: [[42]]} = Repo.query!("SELECT 42")
    assert Oban.config().repo == Repo
    assert Oban.config().testing == :manual
  end

  test "the migrated database stores jobs without executing them during tests" do
    args = %{"token" => Ecto.UUID.generate()}
    assert {:ok, %Oban.Job{state: "available"}} = args |> DatabaseWorker.new() |> Oban.insert()
    assert_enqueued(worker: DatabaseWorker, args: args, queue: :default)
  end

  test "the supervised Oban instance can drain a stored job" do
    args = %{"token" => Ecto.UUID.generate()}
    {:ok, job} = args |> DatabaseWorker.new() |> Oban.insert()

    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :default)
    assert Repo.get!(Oban.Job, job.id).state == "completed"
  end
end
