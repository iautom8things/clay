defmodule Clay.Agent.RuntimeTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.Agent.{Backend, Claude, Codex, Usage}

  # Claude Code 2.1.318 frames from a real Haiku 5.5 turn on a plan sign-in,
  # trimmed to the fields Clay reads (test/fixtures/agent/claude_runtime.jsonl).
  @frames "../../fixtures/agent/claude_runtime.jsonl"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)

  @init Enum.find(@frames, &(&1["subtype"] == "init"))
  @rate Enum.find(@frames, &(&1["type"] == "rate_limit_event"))
  @result Enum.find(@frames, &(&1["type"] == "result"))
  @session @init["session_id"]
  # The one model the recorded result billed.
  @billed @result["modelUsage"] |> Map.keys() |> hd()

  defp clay(status), do: %{@init | "mcp_servers" => [%{"name" => "clay", "status" => status}]}
  defp rate(info), do: %{@rate | "rate_limit_info" => info}

  @tag spec: "clay.agent_runtime.claude_init"
  test "Claude init names the model, the payer and the capabilities, and needs Clay's tools" do
    ok = fn runtime -> [{:session, @session}, {:runtime, runtime}] end
    recorded = Claude.decode(@init)
    assert [{:session, @session}, {:runtime, runtime}] = recorded
    assert runtime.model == @billed
    assert runtime.model == "claude-haiku-5-5"
    assert runtime.payer == :plan
    assert "interrupt_receipt_v1" in runtime.capabilities

    for {frame, expected} <- [
          {%{@init | "apiKeySource" => "ANTHROPIC_API_KEY"}, ok.(%{runtime | payer: :api_key})},
          {%{@init | "apiKeySource" => "/login managed key"}, ok.(%{runtime | payer: :api_key})},
          {Map.delete(@init, "apiKeySource"), ok.(%{runtime | payer: nil})},
          {%{@init | "model" => "claude-haiku-5-5[1m]"},
           ok.(%{runtime | model: "claude-haiku-5-5"})},
          {%{@init | "model" => "../../etc"}, ok.(%{runtime | model: nil})},
          {%{@init | "capabilities" => "interrupt"}, ok.(%{runtime | capabilities: []})},
          {clay("pending"), recorded},
          {Map.delete(@init, "mcp_servers"), recorded},
          {clay("failed"), [{:fail, Backend.tools_missing()}]},
          {clay("needs-auth"), [{:fail, Backend.tools_missing()}]},
          {clay("disabled"), [{:fail, Backend.tools_missing()}]},
          {%{@init | "mcp_servers" => [%{"name" => "other", "status" => "connected"}]},
           [{:fail, Backend.tools_missing()}]}
        ] do
      assert Claude.decode(frame) == expected
    end
  end

  @tag spec: "clay.agent_runtime.plan_window"
  test "a rate limit event becomes the plan window it binds on" do
    seven_day = %{
      source: "claude",
      label: "Claude plan",
      window: "seven_day",
      used_percent: 47.0,
      resets_at: ~U[2026-11-11 02:00:00Z]
    }

    # The documented SDK shape puts utilization at the top level.
    documented = %{
      "status" => "allowed_warning",
      "rateLimitType" => "five_hour",
      "utilization" => 0.85,
      "resetsAt" => 1_794_000_000
    }

    five_hour = %{seven_day | window: "five_hour", used_percent: 85.0}

    # Past the plan's limit, Claude extra usage bills real money.
    overage =
      Map.merge(@rate["rate_limit_info"], %{
        "status" => "rejected",
        "overageStatus" => "allowed",
        "isUsingOverage" => true
      })

    extra = {:runtime, %{payer: :extra_usage}}

    for {frame, expected} <- [
          {@rate, [{:plan, seven_day}]},
          {rate(overage), [extra, {:plan, seven_day}]},
          {rate(%{overage | "isUsingOverage" => "true"}), [{:plan, seven_day}]},
          {rate(%{documented | "rateLimitType" => "overage"}), [extra]},
          {rate(documented),
           [{:plan, %{five_hour | resets_at: DateTime.from_unix!(1_794_000_000)}}]},
          {rate(Map.put(documented, "resetsAt", "soon")),
           [{:plan, %{five_hour | resets_at: nil}}]},
          {rate(Map.delete(documented, "utilization")), []},
          {rate(%{documented | "utilization" => "85%"}), []},
          {rate(%{documented | "utilization" => -0.1}), []},
          {rate(Map.delete(documented, "rateLimitType")), []},
          {%{"type" => "rate_limit_event"}, []}
        ] do
      assert Claude.decode(frame) == expected
    end

    # Each request can report the window again; the row keeps the last.
    [{:plan, first}] = Claude.decode(@rate)
    later = %{first | used_percent: 48.0}

    assert Usage.new() |> Usage.put_plan(first) |> Usage.put_plan(later) |> Map.get(:plan) ==
             later
  end

  @tag spec: "clay.agent_runtime.claude_init"
  test "the result lists every model it billed beside its usage" do
    assert [{:usage, {:result, _}, counts}, {:runtime, %{models: [@billed]}}, {:done, nil}] =
             Claude.decode(@result)

    assert counts["output"] == 4
    assert counts["cumulative_cost_usd"] == @result["total_cost_usd"]

    two = Map.put(@result["modelUsage"], "claude-sonnet-5-5", %{})

    assert {:runtime, %{models: Enum.sort(["claude-sonnet-5-5", @billed])}} in Claude.decode(
             Map.put(@result, "modelUsage", two)
           )

    refute Enum.any?(Claude.decode(Map.delete(@result, "modelUsage")), &match?({:runtime, _}, &1))
  end

  @tag spec: "clay.agent_runtime.resolved_model"
  test "init's model replaces the settings guess, and effort stays the one Clay passed" do
    guess = %{Usage.new() | choice: %{model: "claude-sonnet-5-5", effort: "medium"}}

    for {state, info, expected} <- [
          {%{guess | passed: %{model: nil, effort: "low"}}, %{model: "claude-haiku-5-5"},
           %{model: "claude-haiku-5-5", effort: "low"}},
          {guess, %{model: "claude-haiku-5-5"}, %{model: "claude-haiku-5-5", effort: nil}},
          {guess, %{model: "claude-sonnet-5-5"}, guess.choice},
          {guess, %{model: nil}, guess.choice},
          {%{guess | choice: %{model: nil, effort: nil}}, %{models: ["claude-haiku-5-5"]},
           %{model: "claude-haiku-5-5", effort: nil}}
        ] do
      assert Usage.put_runtime(state, info).choice == expected
    end

    state = Usage.put_runtime(Usage.new(), %{payer: :plan})
    assert state.payer == :plan
    assert Usage.put_runtime(%{state | payer: :clay}, %{payer: :api_key}).payer == :clay
    assert Usage.put_runtime(state, %{models: [@billed]}).payer == :plan
    # One request on extra usage bills the turn, whatever arrives after it.
    extra = Usage.put_runtime(state, %{payer: :extra_usage})
    assert extra.payer == :extra_usage
    assert Usage.put_runtime(extra, %{payer: :plan, model: @billed}).payer == :extra_usage
  end

  @tag spec: "clay.agent_runtime.usage_line"
  test "the usage line leads with the plan window on a plan and with dollars on an API key" do
    counts = %{"ordinary_input" => 3, "cache_write" => 20, "cache_read" => 300, "output" => 40}
    resets = ~U[2026-11-10 12:00:00Z]

    state =
      Usage.new()
      |> Usage.put(:turn, Map.put(counts, "cumulative_cost_usd", 0.0125))
      |> Usage.put_runtime(%{model: "claude-haiku-5-5", payer: :plan})
      |> Usage.put_plan(%{
        source: "claude",
        label: "Claude plan",
        window: "seven_day",
        used_percent: 4.0,
        resets_at: resets
      })

    row =
      state
      |> Usage.summary("claude")
      |> Map.merge(%{"backend" => "claude", "at" => "2026-11-05T12:00:00Z"})

    assert row["payer"] == "plan"

    assert row["plan"] == %{
             "source" => "claude",
             "label" => "Claude plan",
             "window" => "seven_day",
             "used_percent" => 4.0,
             "resets_at" => "2026-11-10T12:00:00Z"
           }

    tokens = "Tokens: 3 input, 20 cache write, 300 cache read, 40 output."

    assert Usage.line(row) ==
             "Claude · Haiku 5.5. Claude plan · 7-day window 4% used, resets #{local(resets, "%b %-d")}. " <>
               "API equivalent $0.01. " <> tokens

    assert Usage.estimate(row) ==
             {"API-equivalent estimate, not billed", "$0.012500. Claude Code reported estimate."}

    assert Usage.text(row) ==
             Usage.line(row) <>
               " API-equivalent estimate, not billed: $0.012500. Claude Code reported estimate."

    # A reset within a day of the turn is a time; a plan with no window is still named.
    soon = %{row | "plan" => %{row["plan"] | "resets_at" => "2026-11-05T15:30:00Z"}}
    assert Usage.line(soon) =~ "resets #{local(~U[2026-11-05 15:30:00Z], "%H:%M")}."

    assert Usage.line(Map.delete(row, "plan")) =~
             "Claude · Haiku 5.5. On your Claude plan. API equivalent $0.01. Tokens:"

    key = %{row | "payer" => "api_key", "plan" => nil}

    for payer <- ~w(api_key clay) do
      billed = Map.put(key, "payer", payer)

      assert Usage.line(billed) ==
               "Claude · Haiku 5.5. #{tokens} Estimated API cost: $0.012500. Claude Code reported estimate."

      assert Usage.estimate(billed) == nil
      assert Usage.text(billed) == Usage.line(billed)
    end

    extra = %{row | "payer" => "extra_usage"}

    assert Usage.line(extra) ==
             "Claude · Haiku 5.5. Claude plan · 7-day window 4% used, resets #{local(resets, "%b %-d")}. " <>
               tokens <>
               " Billed to Claude extra usage, estimated: $0.012500. Claude Code reported estimate."

    assert Usage.estimate(extra) == nil

    # Without a payer, API-equivalent dollars do not claim whether they were billed.
    unknown = Map.drop(key, ["payer"])
    assert Usage.line(unknown) == "Claude · Haiku 5.5. API equivalent $0.01. " <> tokens
    assert {"API-equivalent estimate", _} = Usage.estimate(unknown)

    for {price, cents} <- [
          {0, "$0.00"},
          {0.004, "$0.00"},
          {0.126, "$0.13"},
          {1234.567, "$1234.57"}
        ] do
      assert Usage.line(Map.put(row, "estimated_cost_usd", price)) =~ "API equivalent #{cents}."
    end

    for price <- [nil, "0.46", -1] do
      refute Usage.line(Map.put(row, "estimated_cost_usd", price)) =~ "API equivalent $"
    end

    google = row |> Map.put("provider", "antigravity") |> Map.put("estimated_cost_usd", nil)
    assert Usage.line(google) =~ "Tokens: 3 input"
    refute Usage.line(google) =~ "API equivalent"
    assert Usage.estimate(google) == nil
  end

  @tag spec: "clay.agent_runtime.usage_line"
  test "plan windows read the same from any vendor name, and forged rows never raise" do
    row = %{"payer" => "plan", "at" => "2026-11-05T12:00:00Z"}

    for {window, words} <- [
          {"seven_day", "7-day window"},
          {"five_hour", "5-hour window"},
          {"seven_day_opus", "7-day Opus window"},
          {"weekly", "weekly window"},
          {"weekly window", "weekly window"}
        ] do
      plan = %{"label" => "ChatGPT plan", "window" => window, "used_percent" => 76}
      assert Usage.line(Map.put(row, "plan", plan)) =~ "ChatGPT plan · #{words} 76% used."
    end

    for plan <- [
          %{"label" => "x", "window" => "seven_day", "used_percent" => "4"},
          %{"label" => 1, "window" => "seven_day", "used_percent" => 4},
          %{"label" => "x", "window" => "seven_day", "used_percent" => 4, "resets_at" => 17},
          %{"label" => "x", "window" => "seven_day", "used_percent" => 4, "resets_at" => "soon"},
          "seven_day"
        ] do
      assert is_binary(Usage.line(Map.put(row, "plan", plan)))
    end
  end

  @tag spec: "clay.agent_runtime.tools_required"
  test "Codex's stderr line for a required MCP server that failed stops the turn" do
    line =
      "Error: thread/start: thread/start failed: error creating thread: Fatal error: Failed to " <>
        "initialize session: required MCP servers failed to initialize: clay: handshaking with MCP server failed"

    assert Backend.decode_line(Codex, line) == [{:fail, Backend.tools_missing()}]
    assert Backend.decode_line(Codex, "Reading additional input from stdin...") == []
    assert Backend.decode_line(Claude, line) == []
  end

  defp local(at, format) do
    at
    |> DateTime.to_unix()
    |> :calendar.system_time_to_local_time(:second)
    |> NaiveDateTime.from_erl!()
    |> Calendar.strftime(format)
  end
end
