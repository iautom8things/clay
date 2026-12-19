defmodule Clay.Agent.HandoffTest do
  # shared: application config workspace and handoff token/time budgets are global
  use Clay.DataCase, async: false
  @moduletag area: :agent
  @moduletag spec: "clay.model_choice.commands"

  alias Clay.{Chat, History, Projects, Scene}
  alias Clay.Agent.Handoff
  alias Clay.Workpad.Drafts

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    originals =
      for key <- [:workspace, Handoff],
          do: {key, Application.fetch_env(:clay, key)}

    Application.put_env(:clay, :workspace, tmp)

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env(originals)
      History.settle()
    end)

    {:ok, project} = Projects.create("Handoff Box")
    File.write!(Path.join(project.dir, "main.scad"), "cube([40, 30, 20]);\n")

    :ok =
      Scene.save(
        project,
        Scene.from_map(%{
          "objects" => [
            %{
              "id" => "lid",
              "name" => "Lid",
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "main.scad"}
            }
          ]
        })
      )

    %{project: project}
  end

  test "returns nil on a brand-new conversation with only the current turn's message", %{
    project: project
  } do
    user = Chat.append(project, :user, text: "Make a box")
    assert Handoff.carry(project, "claude", nil, exclude_ids: [user["id"]], sync: true) == nil
  end

  test "builds structured handoff across harness switch with goal, turns, revision, drafts, open items and attachments",
       %{project: project} do
    Chat.append(project, :user,
      text: "Design a domino box with magnetic lid",
      images: [".clay/media/ref.jpg"]
    )

    Chat.append(project, :assistant, text: "I created the initial 220x160 mm box.")
    Chat.append(project, :turn_end, turn_id: "t1", backend: "claude", session: "claude-s1")

    Chat.append(project, :user, text: "Make the walls 3 mm thick instead of 2 mm")

    Chat.append(project, :question,
      text: "Should magnets sit in the corners?",
      options: ["Yes", "No"]
    )

    Chat.append(project, :turn_end, turn_id: "t2", backend: "claude", session: "claude-s1")

    {:ok, _rev} = History.checkpoint(project, "Thickened walls to 3 mm", "agent")
    {:ok, _draft} = Drafts.open(project, "Magnetic lid")

    current = Chat.append(project, :user, text: "Yes, put 6x2 mm magnets in all 4 corners")

    handoff =
      Handoff.carry(project, "codex", nil, exclude_ids: [current["id"]], sync: true)

    assert is_binary(handoff)
    assert handoff =~ "<clay-handoff>"
    assert handoff =~ "</clay-handoff>"
    assert handoff =~ "switching from Claude to Codex"
    assert handoff =~ "Design a domino box with magnetic lid"
    assert handoff =~ "Make the walls 3 mm thick instead of 2 mm"
    assert handoff =~ "Latest revision: #1 (Thickened walls to 3 mm)"
    assert handoff =~ "Main scene objects (1): Lid"
    assert handoff =~ "Active drafts: Magnetic lid"
    assert handoff =~ "Unanswered question to user: Should magnets sit in the corners?"
    assert handoff =~ ".clay/media/ref.jpg"
    refute handoff =~ "put 6x2 mm magnets in all 4 corners"
  end

  test "builds delta-only handoff when returning to an earlier native session after another harness ran",
       %{project: project} do
    Chat.append(project, :user, text: "Start a tea tray")
    Chat.append(project, :assistant, text: "Built the base tray.")
    Chat.append(project, :turn_end, turn_id: "t1", backend: "claude", session: "claude-s1")

    # No other harness ran yet: resuming Claude needs no handoff.
    next_same = Chat.append(project, :user, text: "Add handles")

    assert Handoff.carry(project, "claude", "claude-s1",
             exclude_ids: [next_same["id"]],
             sync: true
           ) == nil

    # Codex handles a turn while Claude is away.
    Chat.append(project, :assistant, text: "Codex added curved side handles.")
    Chat.append(project, :turn_end, turn_id: "t2", backend: "codex", session: "codex-s1")

    # Returning to Claude's existing session carries ONLY the missed Codex turn.
    return_msg = Chat.append(project, :user, text: "Round the top lip too")

    handoff =
      Handoff.carry(project, "claude", "claude-s1",
        exclude_ids: [return_msg["id"]],
        sync: true
      )

    assert is_binary(handoff)
    assert handoff =~ "Returning to your Claude session after Codex"
    assert handoff =~ "Turns since your last message"
    assert handoff =~ "Codex added curved side handles."
    refute handoff =~ "Built the base tray."
    refute handoff =~ "Round the top lip too"
  end

  test "respects stale-session recovery, conversation_reset boundary, token budget and never nests",
       %{project: project} do
    Chat.append(project, :user, text: "Old conversation before reset")
    Chat.append(project, :assistant, text: "Old reply")
    Chat.append(project, :conversation_reset, backend: "claude")

    Chat.append(project, :user,
      text: "<clay-handoff>nested noise</clay-handoff>\nFresh project goal"
    )

    Chat.append(project, :assistant, text: String.duplicate("detail ", 300))
    Chat.append(project, :user, text: "Newest correction that must stay")
    Chat.append(project, :turn_end, turn_id: "t1", backend: "claude", session: "dead-sess")

    Application.put_env(:clay, Handoff, tokens: 240, budget_ms: 2_500)
    current = Chat.append(project, :user, text: "Continue")

    handoff =
      Handoff.carry(project, "claude", nil,
        exclude_ids: [current["id"]],
        reason: :stale_session,
        sync: true
      )

    assert is_binary(handoff)
    assert handoff =~ "previous session could not be resumed"
    assert handoff =~ "Newest correction that must stay"
    refute handoff =~ "Old conversation before reset"
    refute handoff =~ "nested noise"
    assert handoff =~ "earlier turn(s) were omitted"
  end

  test "last_seen_event_id tracks cursor from turn_end and usage rows", %{project: project} do
    assert Handoff.last_seen_event_id(project, "grok", "g-1") == 0

    Chat.append(project, :status,
      text: "Grok usage",
      level: "info",
      usage: %{"backend" => "grok", "session" => "g-1"}
    )

    first = Handoff.last_seen_event_id(project, "grok", "g-1")
    assert first > 0

    Chat.append(project, :turn_end, turn_id: "t9", backend: "grok", session: "g-1")
    second = Handoff.last_seen_event_id(project, "grok", "g-1")
    assert second > first
  end
end
