defmodule Clay.DurableChatTest do
  use Clay.DataCase, async: true
  @moduletag area: :history
  alias Clay.{Chat, Project}
  alias Clay.Chat.Event

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    project = %Project{slug: "durable", dir: dir}
    Chat.subscribe(Project.key(project))
    %{project: project}
  end

  test "an acknowledged event survives deletion of the exported file", %{project: project} do
    entry = Chat.append(project, :user, text: "Keep this request")
    assert_receive {:chat, ^entry}
    assert Chat.history(project) == [entry]
    assert :ok = Chat.export(project)
    File.rm!(Project.path(project, "chat.jsonl"))
    assert Chat.history(project) == [entry]
  end

  test "legacy import happens once and clear cannot resurrect it", %{project: project} do
    File.mkdir_p!(Project.clay_dir(project))
    entry = %{"id" => "old", "kind" => "assistant", "text" => "Legacy reply"}
    path = Project.path(project, "chat.jsonl")
    File.write!(path, Jason.encode!(entry) <> "\ntruncated{\n")
    assert Chat.history(project) == [entry]
    File.write!(path, Jason.encode!(Map.put(entry, "text", "Changed export")) <> "\n")
    assert Chat.history(project) == [entry]
    Chat.clear(project)
    File.write!(path, Jason.encode!(entry) <> "\n")
    assert Chat.history(project) == []
  end

  for linked <- [:file, :directory, :root] do
    test "legacy import rejects a symlink at the #{linked}", %{project: project} do
      victim = %{project | dir: Path.join(project.dir, "victim")}
      project = %{project | dir: Path.join(project.dir, "importing")}
      File.mkdir_p!(Project.clay_dir(victim))
      entry = %{"id" => "other-project", "kind" => "assistant", "text" => "Another tenant's chat"}
      File.write!(Project.path(victim, "chat.jsonl"), Jason.encode!(entry) <> "\n")

      link =
        case unquote(linked) do
          :file ->
            File.mkdir_p!(Project.clay_dir(project))
            File.ln_s!(Project.path(victim, "chat.jsonl"), Project.path(project, "chat.jsonl"))
            Project.path(project, "chat.jsonl")

          :directory ->
            File.mkdir_p!(project.dir)
            File.ln_s!(Project.clay_dir(victim), Project.clay_dir(project))
            Project.clay_dir(project)

          :root ->
            File.ln_s!(victim.dir, project.dir)
            project.dir
        end

      assert Chat.history(project) == []
      assert Repo.aggregate(Event, :count) == 0
      File.rm!(link)
      File.mkdir_p!(Project.clay_dir(project))
      File.write!(Project.path(project, "chat.jsonl"), Jason.encode!(entry) <> "\n")
      assert Chat.history(project) == []
    end
  end

  test "publishing is idempotent and exports exclude pending and rejected requests", %{
    project: project
  } do
    assert {:ok, private} = Chat.append_private(project, text: "Private request")
    assert {:ok, approved} = Chat.append_private(project, text: "Approved request")
    assert {:ok, %{"id" => _}} = Chat.publish(project, approved["id"])
    assert {:error, :published} = Chat.publish(project, approved["id"])
    assert Chat.history(project) == [approved]
    assert Chat.conversation(project) == [private, approved]
    assert :ok = Chat.export(project)
    body = File.read!(Project.path(project, "chat.jsonl"))
    assert [approved] == Enum.map(String.split(body, "\n", trim: true), &Jason.decode!/1)
  end

  test "streamed text is committed before its broadcast and final reply replaces the draft", %{
    project: project
  } do
    Chat.begin_turn(project)
    Chat.delta(project, "Partial ")
    assert_receive {:chat_draft, "Partial "}
    assert Chat.draft(project) == "Partial "
    Chat.delta(project, "reply")
    assert_receive {:chat_draft, "Partial reply"}
    assert Chat.draft(project) == "Partial reply"
    assert Chat.history(project) == []
    final = Chat.reply(project, "Complete reply")
    assert_receive {:chat, ^final}
    assert Chat.draft(project) == ""
    Chat.end_turn(project)
    assert Chat.history(project) == [final]
  end

  test "interrupted streams become history and recovery does not duplicate them", %{
    project: project
  } do
    user = Chat.append(project, :user, text: "Build it")
    Chat.begin_turn(project)
    Chat.delta(project, "Work saved before interruption")
    assert {:ok, :ok} = Repo.transaction(&Chat.recover_turns/0)

    assert [
             ^user,
             %{"text" => "Work saved before interruption", "interrupted" => true},
             %{"kind" => "status", "level" => "error"}
           ] = Chat.history(project)

    history = Chat.history(project)
    assert {:ok, :ok} = Repo.transaction(&Chat.recover_turns/0)
    assert Chat.history(project) == history
    assert Chat.draft(project) == ""
  end

  test "history limits use database order and projects cannot read each other's entries", %{
    project: project
  } do
    entries = for n <- 1..3, do: Chat.append(project, :assistant, text: to_string(n))
    other = %Project{slug: "other", dir: Path.join(project.dir, "other")}
    Chat.append(other, :assistant, text: "Another project")
    assert Chat.history(project, 2) == Enum.take(entries, -2)
    assert [%{"text" => "Another project"}] = Chat.history(other)
    assert Repo.aggregate(Event, :count) == 4
  end

  test "screening recovery notices persist while database failure notices stay transient", %{
    project: project
  } do
    notice = Chat.notify(project, text: "Held for review", level: "error")
    transient = Chat.notify_transient(project, text: "Could not save", level: "error")
    assert_receive {:chat, ^notice}
    assert_receive {:chat, ^transient}
    assert Chat.history(project) == [notice]
  end

  @tag spec: "clay.drafting_pictures.not_the_design"
  test "exports omit working material and pad queries stay inside their project", %{
    project: project
  } do
    user = Chat.append(project, :user, text: "Make a cube")
    first = Chat.append(project, :pad_item, source: "look", pictures: ["a.png"])
    other = %{project | dir: Path.join(project.dir, "other")}
    foreign = Chat.append(other, :pad_item, source: "look", pictures: ["private.png"])
    Chat.append(project, :pad_comment, text: "A comment")
    Chat.append(project, :pad_comment_state, state: "waiting")
    last = Chat.append(project, :pad_item, source: "check_fit", pictures: [])
    assert Chat.pad_items(project, first["id"], last["id"]) == [first, last]
    assert Chat.pad_item(project, foreign["id"]) == nil
    assert Chat.pad_items(project, foreign["id"], foreign["id"]) == []
    assert Chat.pad_item(project, user["id"]) == nil
    Chat.export(project)

    assert [user] ==
             Project.path(project, "chat.jsonl")
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.map(&Jason.decode!/1)
  end

  @tag spec: "clay.drafting_pictures.bounded_page"
  test "a sheet reads only the latest 500 items between its bounds", %{project: project} do
    # The boundary under test is the query, so clone one real entry without broadcasts.
    first = Chat.append(project, :pad_item, source: "look", pictures: [])
    rest = for _ <- 1..500, do: Map.put(first, "id", Ecto.UUID.generate())

    rows =
      for entry <- rest,
          do: %{
            project_id: Project.key(project),
            event_id: entry["id"],
            entry: entry,
            draft: false
          }

    assert {500, _} = Repo.insert_all(Event, rows)
    [first, second | _] = entries = [first | rest]

    last = List.last(entries)
    items = Chat.pad_items(project, first["id"], last["id"])
    assert length(items) == 500
    assert hd(items) == second
    assert List.last(items) == last
  end
end
