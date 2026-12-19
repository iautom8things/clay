defmodule Clay.ChatStreamTest do
  use Clay.DataCase, async: true
  @moduletag area: :agent
  alias Clay.{Chat, Project}

  @tag :tmp_dir
  @tag spec: "clay.studio_feedback.draft_persistence"
  test "persisted stream snapshots replace older text and final replies remove the draft", %{
    tmp_dir: dir
  } do
    project = %Project{
      slug: "stream-#{System.unique_integer([:positive])}",
      dir: dir
    }

    Chat.subscribe(Project.key(project))
    Chat.begin_turn(project)
    Chat.persist_draft(project, "First")
    Chat.persist_draft(project, "First and last")
    assert Chat.draft(project) == "First and last"
    final = Chat.reply(project, "Final reply")
    assert_receive {:chat, ^final}
    Chat.end_turn(project)
    assert Chat.draft(project) == ""
    assert Chat.history(project) == [final]
  end
end
