defmodule Clay.DurableJobsTest do
  # shared: jobs.recover/1 and the named Clay.Jobs server share recovery state.
  use Clay.DataCase, async: false
  @moduletag area: :history
  use Oban.Testing, repo: Clay.Repo
  alias Clay.{Chat, Jobs, Project}
  alias Clay.Jobs.{Record, Worker}

  setup do
    project_id = Ecto.UUID.generate()
    Chat.subscribe(project_id)
    %{project_id: project_id}
  end

  @tag :tmp_dir
  @tag spec: ["clay.local_service.recovery", "agents.proposals.metrics"]
  test "delayed boot recovery cannot interrupt this boot's jobs or chat", %{
    project_id: project_id,
    tmp_dir: dir
  } do
    old_chat = %Project{slug: "old-turn", dir: Path.join(dir, "old")}
    new_chat = %Project{slug: "new-turn", dir: Path.join(dir, "new")}
    old_job = Jobs.start(project_id, "export", fn _ -> {:ok, "old"} end)
    Chat.begin_turn(old_chat)
    Chat.delta(old_chat, "Interrupted")
    booted_at = DateTime.utc_now()
    new_job = Jobs.start(project_id, "export", fn _ -> {:ok, "new"} end)

    on_exit(fn ->
      Jobs.take_callback(old_job)
      Jobs.take_callback(new_job)
    end)

    Chat.begin_turn(new_chat)
    Chat.delta(new_chat, "Still running")

    old_log = Repo.get!(Clay.Chat.Log, Project.key(old_chat))
    new_log = Repo.get!(Clay.Chat.Log, Project.key(new_chat))
    assert Clay.Chat.Log.interrupted?(old_log, booted_at)
    refute Clay.Chat.Log.interrupted?(new_log, booted_at)
    assert Clay.Chat.Log.interrupted?(%{old_log | turn_started_at: nil}, booted_at)

    assert :ok = Jobs.recover(booted_at)
    assert Repo.get!(Record, old_job).status == :error
    assert Repo.get!(Record, new_job).status == :running
    assert Repo.get!(Oban.Job, Repo.get!(Record, old_job).oban_id).state == "cancelled"
    assert Repo.get!(Oban.Job, Repo.get!(Record, new_job).oban_id).state == "available"
    refute Repo.get!(Clay.Chat.Log, Project.key(old_chat)).active
    assert Repo.get!(Clay.Chat.Log, Project.key(new_chat)).active
    assert Chat.draft(old_chat) == ""
    assert Chat.draft(new_chat) == "Still running"
  end

  test "jobs and their queue entry commit before acknowledgement and progress merges", %{
    project_id: project_id
  } do
    id =
      Jobs.start(project_id, "export", fn update ->
        update.(stage: "writing plates", fraction: 0.5)
        assert [%{stage: "writing plates", fraction: 0.5}] = Jobs.list(project_id)
        update.(stage: "slicing")
        assert [%{stage: "slicing", fraction: 0.5}] = Jobs.list(project_id)
        {:ok, "Print files ready"}
      end)

    assert_enqueued(worker: Worker, args: %{id: id}, queue: :pipeline)
    assert [%{id: ^id, status: :running}] = Jobs.list(project_id)
    assert %{success: 1} = Oban.drain_queue(queue: :pipeline)
    assert_receive {:job, %{id: ^id, status: :done, fraction: 1.0}}
    assert [%{status: :done, message: "Print files ready"}] = Jobs.list(project_id)
    assert Repo.get!(Record, id).status == :done
  end

  test "failed actions persist and dismissal cannot cross project boundaries", %{
    project_id: project_id
  } do
    id = Jobs.start(project_id, "export", fn _ -> {:error, "No printable parts"} end)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)
    assert [%{status: :error, message: "No printable parts"}] = Jobs.list(project_id)
    assert :ok = Jobs.dismiss(project_id, "invalid")
    Jobs.dismiss(Ecto.UUID.generate(), id)
    assert [%{id: ^id}] = Jobs.list(project_id)
    Jobs.dismiss(project_id, id)
    assert Jobs.list(project_id) == []
    assert Repo.get!(Record, id).dismissed
    Jobs.update(id, stage: "late progress")
    assert Jobs.list(project_id) == []
  end

  test "a missing runtime callback leaves a recoverable error and never replays the action", %{
    project_id: project_id
  } do
    id = Jobs.start(project_id, "export", fn _ -> flunk("must not replay") end)
    assert is_function(Jobs.take_callback(id), 1)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)

    assert [%{id: ^id, status: :error, stage: "interrupted", message: message}] =
             Jobs.list(project_id)

    assert message =~ "Start the action again"
    assert %{success: 0} = Oban.drain_queue(queue: :pipeline)
  end

  test "inline execution can update its durable record before start returns", %{
    project_id: project_id
  } do
    id =
      Oban.Testing.with_testing_mode(:inline, fn ->
        Jobs.start(project_id, "export", fn _ -> {:ok, "Inline export ready"} end)
      end)

    assert [%{id: ^id, status: :done, message: "Inline export ready"}] = Jobs.list(project_id)
    assert Repo.get!(Record, id).status == :done
  end

  @tag :tmp_dir
  test "restarting Jobs preserves a surviving executor and an unrelated live draft", %{
    project_id: project_id,
    tmp_dir: dir
  } do
    project = %Project{slug: "live-chat", dir: dir}
    Chat.begin_turn(project)
    Chat.delta(project, "Still working")
    owner = self()

    id =
      Jobs.start(project_id, "export", fn update ->
        send(owner, {:callback, self()})

        receive do
          :finish -> :ok
        end

        update.(stage: "files written", fraction: 0.75)
        send(owner, :files_written)
        {:ok, "Export ready"}
      end)

    task =
      start_supervised!(
        {Task,
         fn ->
           send(owner, {:drained, Oban.drain_queue(queue: :pipeline)})
         end}
      )

    ref = Process.monitor(task)
    assert_receive {:callback, callback}, to_timeout(second: 15)
    assert :ok = Supervisor.terminate_child(Clay.Supervisor, Jobs)
    assert {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Jobs)
    assert [%{id: ^id, status: :running}] = Jobs.list(project_id)
    assert Repo.get!(Oban.Job, Repo.get!(Record, id).oban_id).state == "executing"
    assert Chat.history(project) == []
    assert Chat.draft(project) == "Still working"
    assert Repo.get!(Clay.Chat.Log, Project.key(project)).active

    send(callback, :finish)
    assert_receive :files_written, to_timeout(second: 15)
    assert_receive {:drained, %{success: 1}}, to_timeout(second: 15)
    assert_receive {:DOWN, ^ref, :process, ^task, :normal}, to_timeout(second: 15)
    assert [%{status: :done, message: "Export ready"}] = Jobs.list(project_id)

    Chat.delta(project, " after Jobs restart")
    Chat.recover_turns()
    assert Chat.draft(project) == ""

    assert [
             %{"text" => "Still working after Jobs restart", "interrupted" => true},
             %{"kind" => "status"}
           ] = Chat.history(project)
  end

  test "a queued callback lost on Jobs restart is interrupted without executing", %{
    project_id: project_id
  } do
    id = Jobs.start(project_id, "export", fn _ -> flunk("lost callback must not run") end)
    assert :ok = Supervisor.terminate_child(Clay.Supervisor, Jobs)
    assert {:ok, _} = Supervisor.restart_child(Clay.Supervisor, Jobs)
    assert [%{id: ^id, status: :running}] = Jobs.list(project_id)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)
    assert [%{id: ^id, status: :error, stage: "interrupted"}] = Jobs.list(project_id)
  end
end
