defmodule Clay.Agent.ActivityTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.Agent.{Activity, Claude, Codex}

  defp run(actions), do: Enum.reduce(actions, Activity.new(), &Activity.apply(&2, &1))

  test "follows the agent from waiting to thinking to writing a file to running a tool" do
    assert %{"phase" => "waiting"} = Activity.view(run([{:phase, :waiting}]))

    thinking = run([{:phase, :waiting}, {:thinking, 50}, {:thinking, 900}])
    assert %{"phase" => "thinking", "tokens" => 900} = Activity.view(thinking)

    writing =
      run([
        {:writing, "Write"},
        {:input, ~s({"file_path": "/p/bat.scad", "content": "// Bat\\nwing = 30;\\n)},
        {:input, "body();\\n"}
      ])

    assert %{"phase" => "writing", "tool" => "Write", "target" => "bat.scad", "lines" => 3} =
             Activity.view(writing)

    running = Activity.apply(writing, {:tool, "render", "bat"})
    assert %{"phase" => "running", "tool" => "render", "target" => "bat"} = Activity.view(running)

    retrying = Activity.apply(running, {:retry, %{attempt: 2, max: 10}})
    assert %{"phase" => "retrying", "attempt" => 2, "max" => 10} = Activity.view(retrying)
  end

  test "tracks concurrent tool calls independently with pass/fail state" do
    state =
      run([
        {:tool, "measure", "lid · base"},
        {:tool_open, "call_1"},
        {:tool, "look", "front · lid"},
        {:tool_open, "call_2"}
      ])

    view = Activity.view(state)
    assert length(view["calls"]) == 2

    assert Enum.map(view["calls"], &{&1["id"], &1["tool"], &1["state"]}) == [
             {"call_1", "measure", "running"},
             {"call_2", "look", "running"}
           ]

    # Finishing call_1 keeps call_2 running as the active phase/tool.
    after_first = Activity.apply(state, {:tool_closed, "call_1"})
    view2 = Activity.view(after_first)
    assert view2["phase"] == "running"
    assert view2["tool"] == "look"

    assert Enum.map(view2["calls"], &{&1["id"], &1["state"]}) == [
             {"call_1", "done"},
             {"call_2", "running"}
           ]

    # Failing call_2 records failed state cleanly.
    after_fail =
      after_first
      |> Activity.apply({:tool_closed, "call_2"})
      |> Activity.apply({:tool_failed, "call_2"})

    view3 = Activity.view(after_fail)

    assert Enum.map(view3["calls"], &{&1["id"], &1["state"]}) == [
             {"call_1", "done"},
             {"call_2", "failed"}
           ]
  end

  test "a long file is worth a narration at 25 lines, then every 100" do
    start = run([{:writing, "Write"}, {:input, ~s({"file_path": "/p/bat.scad", "content": ")}])
    assert Activity.milestone(start) == nil

    twenty_five = Activity.apply(start, {:input, String.duplicate("cube(1);\\n", 25)})
    assert {excerpt, noted} = Activity.milestone(twenty_five)
    assert excerpt =~ "cube(1);\ncube(1);"
    assert Activity.milestone(noted) == nil

    more = Activity.apply(noted, {:input, String.duplicate("x\\n", 99)})
    assert Activity.milestone(more) == nil
    assert {_, _} = Activity.milestone(Activity.apply(more, {:input, "y\\n"}))
  end

  test "a new phase is news; a new count is not" do
    view = Activity.view(run([{:thinking, 50}]))
    assert Activity.changed?(nil, view)
    refute Activity.changed?(view, %{view | "tokens" => 900})
    assert Activity.changed?(view, %{view | "phase" => "writing"})
  end

  describe "the CLIs' live events" do
    test "Claude: a request, thinking, a retry, a streaming tool call and its result" do
      assert Claude.decode(%{"type" => "system", "subtype" => "status", "status" => "requesting"}) ==
               [{:phase, :waiting}]

      assert Claude.decode(%{
               "type" => "system",
               "subtype" => "thinking_tokens",
               "estimated_tokens" => 150
             }) == [{:thinking, 150}]

      assert Claude.decode(%{
               "type" => "system",
               "subtype" => "api_retry",
               "attempt" => 2,
               "max_retries" => 10
             }) == [{:retry, %{attempt: 2, max: 10}}]

      assert Claude.decode(%{
               "type" => "stream_event",
               "event" => %{
                 "type" => "content_block_start",
                 "content_block" => %{"type" => "tool_use", "name" => "mcp__clay__render"}
               }
             }) == [{:writing, "render"}]

      assert Claude.decode(%{
               "type" => "stream_event",
               "event" => %{
                 "type" => "content_block_delta",
                 "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"id")}
               }
             }) == [{:input, ~s({"id")}]

      assert Claude.decode(%{
               "type" => "user",
               "message" => %{
                 "content" => [
                   %{
                     "type" => "tool_result",
                     "tool_use_id" => "t1",
                     "content" => [
                       %{"type" => "text", "text" => "Rendered bat"},
                       %{"type" => "image"}
                     ]
                   }
                 ]
               }
             }) == [{:tool_closed, "t1"}, {:result, "Rendered bat\n"}, {:tool_ok, "t1"}]
    end

    test "Codex: a turn, reasoning, a tool call and its result" do
      assert Codex.decode(%{"type" => "turn.started"}) == [{:phase, :waiting}]

      assert Codex.decode(%{
               "type" => "item.completed",
               "item" => %{"type" => "reasoning", "text" => "Pins need 0.4 mm"}
             }) == [{:thought, "Pins need 0.4 mm"}]

      assert [{:tool, "render", _}, {:call, "render", %{"id" => "bat"}}, {:tool_open, "i1"}] =
               Codex.decode(%{
                 "type" => "item.started",
                 "item" => %{
                   "id" => "i1",
                   "type" => "mcp_tool_call",
                   "tool" => "render",
                   "arguments" => ~s({"id": "bat"})
                 }
               })

      assert Codex.decode(%{
               "type" => "item.completed",
               "item" => %{
                 "id" => "i2",
                 "type" => "command_execution",
                 "aggregated_output" => "ok"
               }
             }) == [{:tool_closed, "i2"}, {:result, "ok"}]
    end

    test "the small model's answer: Claude's JSON result, Codex's last message" do
      assert Claude.answer(
               "warning: something\n" <>
                 Jason.encode!(%{
                   "type" => "result",
                   "is_error" => false,
                   "result" => "Sketching"
                 })
             ) == "Sketching"

      assert Claude.answer(Jason.encode!(%{"is_error" => true, "result" => "x"})) == nil

      codex =
        Enum.map_join(
          [
            %{"type" => "thread.started", "thread_id" => "t"},
            %{
              "type" => "item.completed",
              "item" => %{"type" => "agent_message", "text" => "Shaping"}
            }
          ],
          "\n",
          &Jason.encode!/1
        )

      assert Codex.answer("Reading additional input from stdin...\n" <> codex) ==
               "Shaping"
    end
  end
end
