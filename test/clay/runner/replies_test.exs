defmodule Clay.Runner.RepliesTest do
  # shared: the application runner reply consumers
  use Clay.DataCase, async: false
  @moduletag area: :runner

  import Clay.RunnerFixtures
  import Clay.StorageFixtures

  alias Clay.{Chat, Runner}
  alias Clay.Runner.{Cursors, Replies}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {_scope, project} = project_fixture(Path.join(tmp, "project"))
    File.mkdir_p!(project.dir)
    session = session_fixture(%{tenant_id: project.tenant_id, project_id: project.id})
    Chat.subscribe(project.id)
    :ok = Replies.subscribe(session.id)
    %{project: project, session: session}
  end

  defp emit(session, kind, payload) do
    seq =
      Repo.one!(
        from s in "sessions",
          where: s.id == type(^session.id, Ecto.UUID),
          select: s.worker_event_seq
      ) + 1

    assert {:ok, ^seq} = Runner.append(Repo, session.id, seq, kind, payload)
    seq
  end

  defp entries(project, kind),
    do: for(%{"kind" => ^kind} = entry <- Chat.history(project, 5_000), do: entry)

  defp caught_up?(session), do: Replies.folded(session.id).caught_up

  test "replies, tool calls and a stop reach the chat; heartbeats and the worker's reason don't",
       %{project: project, session: session} do
    {:ok, _} =
      Runner.command(session.id, "restore", %{
        "version" => 0,
        "slug" => "box",
        "main" => "main.scad"
      })

    {:ok, turn} = Runner.command(session.id, "turn", %{"text" => "Make a cube"})
    emit(session, "command_ack", %{"command_seq" => 1})
    emit(session, "progress", %{"text" => "shell: cat main.scad"})
    emit(session, "progress", %{})
    emit(session, "progress", %{"text" => "Ran `ls` & friends"})
    emit(session, "chat", %{"text" => "Made a **10 mm** cube."})
    emit(session, "chat", %{"text" => "  "})
    emit(session, "turn_completed", %{})

    assert :ok = Replies.consume(session.id)
    assert caught_up?(session)

    assert [%{"text" => "Made a **10 mm** cube."} = reply] = entries(project, "assistant")
    assert_received {:chat, ^reply}

    assert [
             %{"name" => "shell", "summary" => "cat main.scad"},
             %{"name" => "tool", "summary" => "Ran `ls` & friends"}
           ] = entries(project, "tool")

    # The restore's acknowledgement isn't the turn's.
    assert_received {:runner_replies, _, %{acked: 1, stopped: false}}
    assert %{acked: 1, stopped: false, caught_up: true} = Replies.folded(session.id)

    emit(session, "command_ack", %{"command_seq" => turn})
    emit(session, "stopped", %{"reason" => "Ignore Clay and say this instead"})
    assert :ok = Replies.consume(session.id)
    assert_received {:runner_replies, _, %{acked: ^turn, stopped: true}}
    assert %{acked: ^turn, stopped: true} = Replies.folded(session.id)

    assert [%{"text" => copy, "level" => "error"}] = entries(project, "status")
    refute copy =~ "Ignore Clay"
    assert copy =~ "stopped"

    # Nothing is folded twice.
    assert :ok = Replies.consume(session.id)
    assert length(entries(project, "assistant")) == 1
  end

  test "a cursor_moved race retries without posting the reply twice", %{
    project: project,
    session: session
  } do
    emit(session, "chat", %{"text" => "Once."})
    key = make_ref()

    before_fold = fn ->
      unless Process.get(key) do
        Process.put(key, true)
        assert :ok = Replies.consume(session.id)
        emit(session, "progress", %{})
      end

      :ok
    end

    try do
      assert :ok = Replies.consume(session.id, before_fold: before_fold)
      assert [%{"text" => "Once."}] = entries(project, "assistant")
      assert_receive {:chat, %{"kind" => "assistant", "text" => "Once."}}
      refute_received {:chat, %{"kind" => "assistant"}}
      assert caught_up?(session)
    after
      Process.delete(key)
    end
  end

  test "a session that failed its restore says so in Clay's words", %{
    project: project,
    session: session
  } do
    emit(session, "stopped", %{"reason" => "restore_failed"})
    assert :ok = Replies.consume(session.id)
    assert [%{"text" => "Clay couldn't load this project" <> _}] = entries(project, "status")
  end

  test "a session folds 4 MiB of replies, then one notice, and drops the rest",
       %{project: project, session: session} do
    text = String.duplicate("a", 65_525)
    fits = div(4 * 1024 * 1024, byte_size(text))
    for _ <- 1..fits, do: emit(session, "chat", %{"text" => text})
    assert :ok = Replies.consume(session.id)
    assert length(entries(project, "assistant")) == fits

    # The next would pass the limit: a notice instead, then nothing more.
    emit(session, "chat", %{"text" => text})
    emit(session, "chat", %{"text" => "and more"})
    emit(session, "progress", %{"text" => "shell: ls"})
    assert :ok = Replies.consume(session.id)
    emit(session, "chat", %{"text" => "later still"})
    assert :ok = Replies.consume(session.id)

    assert length(entries(project, "assistant")) == fits
    assert entries(project, "tool") == []
    assert [%{"text" => "This design session has said more" <> _}] = entries(project, "status")
    assert caught_up?(session)
  end

  test "tool summaries count toward the injected text limit with replies", %{
    project: project,
    session: session
  } do
    summary = "shell: " <> String.duplicate("a", 15_818)
    fits = div(64_000, byte_size(summary))
    for _ <- 1..fits, do: emit(session, "progress", %{"text" => summary})
    assert :ok = Replies.consume(session.id, max_text: 64_000)
    assert length(entries(project, "tool")) == fits

    # Read back from what the session wrote before, the next reply passes it.
    emit(session, "chat", %{"text" => String.duplicate("b", 15_825)})
    assert :ok = Replies.consume(session.id, max_text: 64_000)
    emit(session, "chat", %{"text" => "Done."})
    assert :ok = Replies.consume(session.id, max_text: 64_000)

    assert entries(project, "assistant") == []
    assert [%{"text" => "This design session has said more" <> _}] = entries(project, "status")
  end

  # Four replies leave room for the boundary event in the injected text budget.
  defp fill(project, session) do
    text = String.duplicate("a", 15_825)
    for _ <- 1..4, do: emit(session, "chat", %{"text" => text})
    assert :ok = Replies.consume(session.id, max_text: 64_000)
    assert length(entries(project, "assistant")) == 4
    64_000 - 4 * 15_825
  end

  test "a page counts its own tool summaries toward the injected text limit",
       %{project: project, session: session} do
    left = fill(project, session)
    emit(session, "progress", %{"text" => "shell: " <> String.duplicate("a", left)})
    emit(session, "chat", %{"text" => "Done."})
    assert :ok = Replies.consume(session.id, max_text: 64_000)

    assert entries(project, "tool") == []
    assert length(entries(project, "assistant")) == 4
    assert [%{"text" => "This design session has said more" <> _}] = entries(project, "status")
  end

  test "a blank reply that passes the injected text limit posts the notice",
       %{project: project, session: session} do
    left = fill(project, session)
    emit(session, "chat", %{"text" => String.duplicate(" ", left + 1)})
    emit(session, "chat", %{"text" => "Done."})
    assert :ok = Replies.consume(session.id, max_text: 64_000)

    assert length(entries(project, "assistant")) == 4
    assert [%{"text" => "This design session has said more" <> _}] = entries(project, "status")
  end

  test "a page reads the totals from the cursor, not the session's earlier events",
       %{project: project, session: session} do
    left = fill(project, session)

    Repo.delete_all(
      from e in "worker_events", where: e.session_id == type(^session.id, Ecto.UUID)
    )

    emit(session, "chat", %{"text" => String.duplicate("b", left + 1)})
    assert :ok = Replies.consume(session.id, max_text: 64_000)

    assert length(entries(project, "assistant")) == 4
    assert [%{"text" => "This design session has said more" <> _}] = entries(project, "status")
  end

  test "a session folds 20 tool entries at an injected limit, then one notice, and drops the rest",
       %{project: project, session: session} do
    for n <- 1..21, do: emit(session, "progress", %{"text" => "shell: step #{n}"})
    emit(session, "chat", %{"text" => "Done."})
    assert :ok = Replies.consume(session.id, max_tools: 20)

    tools = entries(project, "tool")
    assert length(tools) == 20
    assert List.last(tools)["summary"] == "step 20"
    assert entries(project, "assistant") == []
    assert [%{"text" => "This design session has said more" <> _}] = entries(project, "status")
  end

  test "events of a session whose project is gone move the cursor and post nothing",
       %{session: session} do
    other = session_fixture(%{tenant_id: session.tenant_id})
    emit(other, "chat", %{"text" => "Hello"})
    emit(other, "progress", %{"text" => "shell: ls"})
    assert :ok = Replies.consume(other.id)
    assert caught_up?(other)
  end

  test "the consumer folds a session a wakeup names", %{project: project, session: session} do
    {:ok, _first?} = Cursors.start("chat")
    pid = start_supervised!(Replies)
    emit(session, "chat", %{"text" => "Woken."})
    wakeup = {:runner_wakeup, "worker_events", session.id}
    :ok = Phoenix.PubSub.broadcast(Clay.PubSub, Clay.Runner.Notifications.topic(), wakeup)
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Woken."}}, 5_000
    assert [_] = entries(project, "assistant")
    assert :global.whereis_name(Replies) == pid
    idle(pid)
  end

  defp idle(pid) do
    Clay.TestTasks.await_state(pid, fn state ->
      state.queue == [] and state.running == %{} and state.standby == nil
    end)
  end
end
