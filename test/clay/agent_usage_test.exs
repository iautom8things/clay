defmodule Clay.Agent.UsageTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.Agent.{Claude, Codex, Usage}

  test "Claude separates cache categories and replaces repeated message snapshots" do
    message = %{
      "id" => "m1",
      "content" => [],
      "usage" => %{
        "input_tokens" => 10,
        "cache_creation_input_tokens" => 20,
        "cache_read_input_tokens" => 30,
        "output_tokens" => 4
      }
    }

    assert [{:usage, scope, counts}] =
             Claude.decode(%{"type" => "assistant", "message" => message})

    assert scope == {:message, "m1"}
    state = Usage.put(Usage.new(), scope, counts)
    state = Usage.put(state, scope, Map.put(counts, "output", 8))
    state = Usage.put(state, scope, counts)
    state = Usage.put(state, {:message, "m2"}, counts)

    assert %{
             "ordinary_input" => 20,
             "cache_write" => 40,
             "cache_read" => 60,
             "output" => 12,
             "estimated_cost_usd" => nil
           } = Usage.summary(state, "claude")

    assert [{:usage, {:result, _}, total}, {:done, nil}] =
             Claude.decode(%{
               "type" => "result",
               "usage" => Map.put(message["usage"], "output_tokens", 15),
               "total_cost_usd" => 0.0123
             })

    state = Usage.put(state, :turn, total)
    state = Usage.put(state, :turn, total)

    assert %{
             "ordinary_input" => 10,
             "cache_write" => 20,
             "cache_read" => 30,
             "output" => 15,
             "estimated_cost_usd" => 0.0123,
             "pricing_basis" => "Claude Code reported estimate"
           } = Usage.summary(state, "claude")
  end

  @tag spec: "clay.agent_runtime.stop"
  test "stopped Claude keeps the largest category counts and only trusts a complete reported cost" do
    snapshot = %{"ordinary_input" => 100, "cache_write" => 20, "cache_read" => 30, "output" => 4}
    state = Usage.new() |> Usage.put({:message, "one"}, snapshot)

    result = %{
      "ordinary_input" => 200,
      "cache_write" => 10,
      "cache_read" => 50,
      "output" => 8,
      "cumulative_cost_usd" => 0.01
    }

    merged = state |> Usage.put_stopped_turn({:result, nil}, result) |> Usage.summary("claude")

    assert Map.take(merged, ~w(ordinary_input cache_write cache_read output)) ==
             %{"ordinary_input" => 200, "cache_write" => 20, "cache_read" => 50, "output" => 8}

    assert merged["estimated_cost_usd"] == nil
    refute Map.has_key?(merged, "cumulative_cost_usd")

    complete = Map.put(result, "cache_write", 20)
    usage = state |> Usage.put_stopped_turn({:result, nil}, complete) |> Usage.summary("claude")
    assert usage["estimated_cost_usd"] == 0.01
    assert usage["cumulative_cost_usd"] == 0.01
  end

  test "Codex subtracts cache writes and reads from inclusive input, without adding reasoning again" do
    assert [{:usage, :session, counts}, {:done, nil}] =
             Codex.decode(%{
               "type" => "turn.completed",
               "usage" => %{
                 "input_tokens" => 9000,
                 "cache_write_input_tokens" => 2000,
                 "cached_input_tokens" => 3000,
                 "output_tokens" => 500,
                 "reasoning_output_tokens" => 100
               }
             })

    assert counts == %{
             "ordinary_input" => 4000,
             "cache_write" => 2000,
             "cache_read" => 3000,
             "output" => 500
           }

    summary = sol_usage() |> Usage.put(:session, counts) |> Usage.summary("codex")
    assert_in_delta summary["estimated_cost_usd"], 0.0183, 1.0e-10
    assert summary["pricing_basis"] == "GPT-6.1 Sol standard short-context rates, 2026-11-05"
  end

  test "missing usage stays unknown while reported zero tokens remain zero" do
    assert Claude.decode(%{"type" => "result"}) == [{:done, nil}]
    assert Codex.decode(%{"type" => "turn.completed", "usage" => %{}}) == [{:done, nil}]
    assert Usage.summary(Usage.new(), "codex") == nil
    assert Usage.total_cost([]) == nil
    assert Usage.total_cost([%{"estimated_cost_usd" => nil}]) == nil

    assert [{:usage, :session, counts}, {:done, nil}] =
             Codex.decode(%{
               "type" => "turn.completed",
               "usage" => %{"input_tokens" => 0, "output_tokens" => 0}
             })

    assert (Usage.new()
            |> Usage.put(:session, counts)
            |> Usage.summary("codex"))["estimated_cost_usd"] == nil

    summary = sol_usage() |> Usage.put(:session, counts) |> Usage.summary("codex")
    assert summary["estimated_cost_usd"] == 0.0
  end

  test "Claude records terminal usage before reporting an error" do
    assert [{:usage, {:result, _}, counts}, {:done, "limit reached"}] =
             Claude.decode(%{
               "type" => "result",
               "is_error" => true,
               "result" => "limit reached",
               "usage" => %{"input_tokens" => 12, "output_tokens" => 3},
               "total_cost_usd" => 0.001
             })

    assert counts["ordinary_input"] == 12
    assert counts["cumulative_cost_usd"] == 0.001
  end

  test "Claude reports a missing resume session from errors, so the agent can start fresh" do
    assert [{:done, "No conversation found with session ID: 3b0f9bd1"}] =
             Claude.decode(%{
               "type" => "result",
               "subtype" => "error_during_execution",
               "is_error" => true,
               "errors" => ["No conversation found with session ID: 3b0f9bd1"]
             })

    assert Claude.decode(%{
             "type" => "result",
             "subtype" => "error_during_execution",
             "is_error" => true
           }) == [{:done, "error_during_execution"}]
  end

  test "both decoders reject invalid numeric categories without replacing them with zero" do
    for key <- ~w(input_tokens cache_creation_input_tokens cache_read_input_tokens output_tokens),
        value <- [Integer.pow(10, 400), -1, 1.5, "12", nil] do
      usage = Map.put(%{"input_tokens" => 100, "output_tokens" => 10}, key, value)

      assert [{:usage, {:result, _}, nil}, {:done, nil}] =
               Claude.decode(%{"type" => "result", "usage" => usage})
    end

    for key <- ~w(input_tokens cache_write_input_tokens cached_input_tokens output_tokens),
        value <- [Integer.pow(10, 400), -1, 1.5, "12", nil] do
      usage = Map.put(%{"input_tokens" => 100, "output_tokens" => 10}, key, value)

      assert [{:usage, :session, nil}, {:done, nil}] =
               Codex.decode(%{"type" => "turn.completed", "usage" => usage})
    end

    assert Codex.decode(%{
             "type" => "turn.completed",
             "usage" => %{
               "input_tokens" => 100,
               "cached_input_tokens" => 80,
               "cache_write_input_tokens" => 30
             }
           }) == [{:usage, :session, nil}, {:done, nil}]
  end

  test "the signed 64-bit token maximum can be priced and oversized reported costs stay unknown" do
    assert [{:usage, :session, counts}, {:done, nil}] =
             Codex.decode(%{
               "type" => "turn.completed",
               "usage" => %{
                 "input_tokens" => 9_223_372_036_854_775_807,
                 "output_tokens" => 1
               }
             })

    summary = sol_usage() |> Usage.put(:session, counts) |> Usage.summary("codex")
    assert is_float(summary["estimated_cost_usd"])
    assert summary["estimated_cost_usd"] > 0

    assert [{:usage, {:result, _}, counts}, {:done, nil}] =
             Claude.decode(%{
               "type" => "result",
               "usage" => %{"input_tokens" => 100, "output_tokens" => 1},
               "total_cost_usd" => Integer.pow(10, 400)
             })

    summary = Usage.new() |> Usage.put(:turn, counts) |> Usage.summary("claude")
    assert summary["estimated_cost_usd"] == nil
    assert Usage.format_cost(Integer.pow(10, 400)) == "unavailable"
  end

  # Recorded with the Agent SDK (runtime-claude-sdk probe/bg.log): a background
  # task's notification ran a second turn in the same process. Each result
  # counts its own turn's tokens and the session's cost so far.
  @tag spec: "clay.agent_runtime.claude_results_add_up"
  test "Claude's results in one process add their tokens and keep the last cost" do
    results = [
      %{
        "input_tokens" => 4,
        "output_tokens" => 128,
        "cache_creation_input_tokens" => 15966,
        "cache_read_input_tokens" => 0,
        "cost" => 0.00354712,
        "uuid" => "r1"
      },
      %{
        "input_tokens" => 4,
        "output_tokens" => 7,
        "cache_creation_input_tokens" => 434,
        "cache_read_input_tokens" => 15966,
        "cost" => 0.0037974799999999998,
        "uuid" => "r2"
      }
    ]

    state =
      Enum.reduce(results, Usage.new(), fn usage, state ->
        {cost, usage} = Map.pop(usage, "cost")
        {uuid, usage} = Map.pop(usage, "uuid")
        line = %{"type" => "result", "uuid" => uuid, "usage" => usage, "total_cost_usd" => cost}
        [{:usage, scope, counts}, {:done, nil}] = Claude.decode(line)
        # The same result twice counts once.
        state |> Usage.put(scope, counts) |> Usage.put(scope, counts)
      end)

    assert %{
             "ordinary_input" => 8,
             "output" => 135,
             "cache_write" => 16400,
             "cache_read" => 15966
           } =
             state.total

    assert state.total["cumulative_cost_usd"] == 0.0037974799999999998
  end

  test "an existing Codex session without a baseline keeps totals without inventing turn usage" do
    project = %Clay.Project{
      slug: "old",
      dir: "/unused",
      agent_backend: "codex",
      agent_settings: %{"codex" => %{"model" => "gpt-6.1-sol"}}
    }

    counts = %{"ordinary_input" => 200, "cache_write" => 0, "cache_read" => 800, "output" => 50}
    state = project |> Usage.new("old-session") |> Usage.put(:session, counts)
    summary = Usage.summary(state, "codex")
    assert summary["ordinary_input"] == nil
    assert summary["estimated_cost_usd"] == nil
    assert summary["cumulative_usage"] == counts
    assert summary["pricing_basis"] == "GPT-6.1 Sol standard short-context rates, 2026-11-05"
    assert Usage.text(summary) =~ "no saved usage baseline"

    project = %{
      project
      | agent_usage: [
          Map.merge(summary, %{
            "backend" => "codex",
            "session" => "old-session"
          })
        ]
    }

    next = Map.new(counts, fn {key, value} -> {key, value * 2} end)
    state = project |> Usage.new("old-session") |> Usage.put(:session, next)
    summary = Usage.summary(state, "codex")
    assert summary["ordinary_input"] == 200
    assert summary["cache_read"] == 800
    assert summary["output"] == 50
    assert_in_delta summary["estimated_cost_usd"], 0.00098, 1.0e-10
  end

  defp sol_usage do
    Usage.new(
      %Clay.Project{
        slug: "usage",
        dir: System.tmp_dir!(),
        agent_backend: "codex",
        agent_settings: %{"codex" => %{"model" => "gpt-6.1-sol"}}
      },
      nil
    )
  end
end
