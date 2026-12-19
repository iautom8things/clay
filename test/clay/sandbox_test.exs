defmodule Clay.SandboxTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Repo
  alias Clay.Test.DatabaseWorker
  alias Ecto.Adapters.SQL.Sandbox

  test "ending sandbox ownership rolls back the stored job" do
    owner = Sandbox.start_owner!(Repo)

    job =
      try do
        {:ok, job} = %{} |> DatabaseWorker.new() |> Oban.insert()
        assert Repo.get!(Oban.Job, job.id).id == job.id
        job
      after
        # Release ownership synchronously before allowing this caller again.
        :ok = Agent.get(owner, fn _ -> Sandbox.checkin(Repo) end)
        Sandbox.stop_owner(owner)
      end

    next_owner = Sandbox.start_owner!(Repo)

    try do
      assert Repo.get(Oban.Job, job.id) == nil
    after
      Sandbox.stop_owner(next_owner)
    end
  end
end
