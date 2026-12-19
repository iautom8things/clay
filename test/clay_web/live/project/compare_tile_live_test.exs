defmodule ClayWeb.Project.CompareTileLiveTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui
  @moduletag spec: "agents.proposals_multicam.tile_live"
  @moduletag :tmp_dir

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Proposals.Proposal
  alias Clay.Scene.Object
  alias ClayWeb.Project.Compare

  @started "2026-12-18T19:32:45Z"
  @at "2026-12-18T19:33:02Z"

  defp card(state \\ :running, fields \\ []) do
    proposal = %Proposal{id: "p1", state: state, metrics: %{"started_at" => @started}}

    Map.merge(
      %{
        proposal: proposal,
        render: nil,
        picture: nil,
        note: nil,
        ended: false,
        error: nil,
        stopped: false,
        parts: 0,
        activity: nil,
        turn: nil,
        narration: nil,
        question: nil,
        answering: nil,
        draft: nil
      },
      Map.new(fields)
    )
  end

  defp chat(card, entries),
    do: Enum.reduce(entries, card, &Compare.progress(&2, :chat, Map.put_new(&1, "at", @at)))

  @turn_start %{"kind" => "turn_start", "id" => "turn-1"}
  @turn_end %{"kind" => "turn_end", "turn_id" => "turn-1"}

  test "a working contender's tile line, note, and live stats follow progress" do
    now_ms = System.system_time(:millisecond)

    card =
      card()
      |> chat([@turn_start, %{"kind" => "tool", "id" => "t1", "name" => "check_fit"}])
      |> Compare.progress(:activity, %{
        "phase" => "thinking",
        "since" => now_ms,
        "tokens" => 12_000
      })
      |> Compare.progress(:usage, %{"cost_usd" => 0.30, "tokens" => 12_000})

    # Tokens tick every second; the tile line leaves them out, while stats carry live cost.
    assert %{
             "line" => "Checking how the parts fit · Thinking it through",
             "since" => @started,
             "stats" => %{"cost_usd" => 0.30, "tokens" => 12_000, "since" => @started}
           } = Compare.tile_live(card)

    note = %{"kind" => "pad_item", "id" => "n1", "note" => "decision", "text" => "Latch at 3 mm"}
    assert %{"note" => "Latch at 3 mm", "ended" => nil} = Compare.tile_live(chat(card, [note]))
  end

  test "before its first step a tile says what Clay or the agent is doing" do
    assert Compare.tile_live(card())["line"] == "Starting the agent"

    assert Compare.tile_live(card(:running, render: %{state: :waiting, position: 2}))["line"] ==
             "Waiting for render, position 2"

    thinking = %{"phase" => "thinking", "since" => 1, "tokens" => 900}
    assert Compare.tile_live(card(:running, activity: thinking))["line"] == "Thinking"

    narrated = card(:running, activity: thinking, narration: "Sizing the lid")
    assert Compare.tile_live(narrated)["line"] == "Sizing the lid · Thinking it through"
  end

  test "a turn that ended, failed, or stopped says so before Clay has measured it" do
    started = chat(card(), [@turn_start])
    assert Compare.tile_live(started)["ended"] == nil

    assert %{"label" => "Finished", "reason" => "Checking what changed", "tone" => "neutral"} =
             Compare.tile_live(chat(started, [@turn_end]))["ended"]

    refused = %{"kind" => "status", "level" => "error", "text" => "Clay refused call_mcp_tool."}

    assert %{
             "label" => "Could not finish",
             "reason" => "Clay refused call_mcp_tool.",
             "tone" => "fail"
           } = Compare.tile_live(chat(started, [refused, @turn_end]))["ended"]

    stopped = %{"kind" => "status", "text" => "Stopped."}

    assert %{
             "label" => "Stopped",
             "reason" => "Stopped. Checking what changed.",
             "tone" => "warn"
           } = Compare.tile_live(chat(started, [stopped]))["ended"]

    asked = %{"kind" => "question", "id" => "q1", "text" => "Hinged or sliding?"}

    assert %{"label" => "Needs your answer", "tone" => "warn"} =
             Compare.tile_live(chat(started, [asked, @turn_end]))["ended"]

    # A follow-up turn starts clean.
    again = chat(started, [refused, @turn_end, %{@turn_start | "id" => "turn-2"}])
    assert Compare.tile_live(again)["ended"] == nil
  end

  test "only running contenders have a live line, by proposal id" do
    done = card(:done, proposal: %Proposal{id: "p2", state: :done, metrics: %{}})
    assert Compare.tile_live(done) == nil
    assert %{"p1" => %{"line" => "Starting the agent"}} = Compare.tile_lives([card(), done])
    refute Map.has_key?(Compare.tile_lives([card(), done]), "p2")
  end

  test "sync_manifest updates color, visibility, transform, and removals without rendering", %{
    tmp_dir: dir
  } do
    project = %Project{id: "proj", slug: "proj", dir: dir}
    File.mkdir_p!(Project.path(project, "out"))

    scene = %Scene{
      objects: [
        %Object{
          id: "latch",
          name: "Latch",
          role: "part",
          color: "#78e1c4",
          visible: false,
          transform: %{"translate" => [5, 0, 2], "rotate" => [0, 0, 0]},
          source: %{"type" => "scad", "file" => "latch.scad"}
        }
      ]
    }

    :ok = Scene.save(project, scene)

    # Unrendered project without out/scene.json stays unrendered.
    assert :no_manifest == Assembly.sync_manifest(project)

    initial = %{
      "version" => 1,
      "objects" => [
        %{
          "id" => "latch",
          "name" => "Latch",
          "role" => "part",
          "color" => "#e8c46a",
          "visible" => true,
          "url" => "/files/proj/out/objects/latch.stl?v=1",
          "matrix" => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        },
        %{
          "id" => "removed_part",
          "name" => "Old",
          "role" => "part",
          "color" => "#aaaaaa",
          "visible" => true,
          "url" => "/files/proj/out/objects/old.stl?v=1"
        }
      ],
      "negatives" => [],
      "collisions" => []
    }

    File.write!(Assembly.manifest_path(project), Jason.encode!(initial))

    assert {:ok, updated} = Assembly.sync_manifest(project)
    assert [%{"id" => "latch"} = row] = updated["objects"]
    assert row["color"] == "#78e1c4"
    assert row["visible"] == false
    assert row["url"] == "/files/proj/out/objects/latch.stl?v=1"
    assert Enum.at(row["matrix"], 3) == 5.0
    assert Enum.at(row["matrix"], 11) == 2.0

    # object_patch produces the matching lightweight cue payload.
    assert %{
             "id" => "latch",
             "color" => "#78e1c4",
             "visible" => false,
             "matrix" => matrix
           } = Assembly.object_patch(project, "latch")

    assert Enum.at(matrix, 3) == 5.0
  end

  test "cue_manifests includes snapshots for copy and scene-mutating tool_completed cues", %{
    tmp_dir: dir
  } do
    project = %Project{id: "proj", slug: "proj", dir: dir}
    File.mkdir_p!(Project.path(project, "out"))

    File.write!(
      Assembly.manifest_path(project),
      Jason.encode!(%{
        "objects" => [%{"id" => "box", "url" => "/files/proj/out/objects/box.stl"}]
      })
    )

    assert %{} ==
             Compare.cue_manifests(project, [
               %{kind: :tool_completed, feed_id: "main", result: %{tool: "scene"}}
             ])

    assert %{"main" => %{"objects" => [%{"id" => "box"}]}} =
             Compare.cue_manifests(project, [
               %{kind: :tool_completed, feed_id: "main", result: %{tool: "update_object"}}
             ])

    assert %{"main" => %{"objects" => [%{"id" => "box"}]}} =
             Compare.cue_manifests(project, [
               %{kind: :copy, feed_id: "main", result: %{from: "main", to: "main"}}
             ])
  end
end
