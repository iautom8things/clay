defmodule Clay.Agent.Codex.TurnTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.Agent.{Codex, Usage}
  alias Clay.Agent.Codex.Turn

  @moduletag spec: "clay.agent_runtime.codex_turn"
  @fixtures Path.expand("../../fixtures/codex/turns", __DIR__)

  defp frames(name) do
    @fixtures |> Path.join(name <> ".jsonl") |> File.stream!() |> Enum.map(&Jason.decode!/1)
  end

  defp fresh(session \\ nil, baseline \\ %{}) do
    Turn.new(
      %{cwd: "/fixture/project", config: %{"mcp_servers" => %{"clay" => %{enabled: true}}}},
      [%{type: "text", text: "hello", text_elements: []}],
      %{model: "gpt-6-luna", effort: "low"},
      session,
      baseline
    )
  end

  defp replay(name, state \\ fresh()) do
    Enum.reduce([:start | frames(name)], {state, []}, fn frame, {state, actions} ->
      {state, next} = Turn.handle(state, frame)
      {state, actions ++ next}
    end)
  end

  defp usage(actions) do
    Enum.reduce(actions, Usage.new(), fn
      {:usage, scope, counts}, usage -> Usage.put(usage, scope, counts)
      {:runtime, info}, usage -> Usage.put_runtime(usage, info)
      {:plan, plan}, usage -> Usage.put_plan(usage, plan)
      _, usage -> usage
    end)
    |> Usage.summary("codex")
  end

  test "fresh stream drives the exchange, streams text and keeps the real model, plan, tools and whole-turn tokens" do
    {state, actions} = replay("fresh")
    methods = for {:write, %{method: method}} <- actions, do: method

    assert methods == [
             "initialize",
             "initialized",
             "account/read",
             "account/rateLimits/read",
             "thread/start",
             "turn/start",
             "account/rateLimits/read"
           ]

    assert {:write,
            %{
              method: "initialize",
              params: %{clientInfo: %{name: "Clay"}, capabilities: %{experimentalApi: false}}
            }} = hd(actions)

    assert {:write,
            %{
              method: "turn/start",
              params: %{model: "gpt-6-luna", effort: "low", input: [%{text: "hello"}]}
            }} = Enum.find(actions, &match?({:write, %{method: "turn/start"}}, &1))

    assert Enum.count(actions, &match?({:delta, _}, &1)) == 24
    assert Enum.any?(actions, &match?({:text, "RECORDING_FRESH" <> _}, &1))
    assert Enum.any?(actions, &match?({:call, "project_status", _}, &1))
    assert Enum.any?(actions, &match?({:tool_open, _}, &1))
    assert Enum.any?(actions, &match?({:tool_closed, _}, &1))
    assert Enum.any?(actions, &match?({:result, _}, &1))
    assert Enum.any?(actions, &match?({:runtime, %{model: "gpt-6-luna"}}, &1))
    assert Enum.any?(actions, &match?({:plan, %{source: "codex"}}, &1))
    assert {:done, nil} in actions
    assert %{"ordinary_input" => 14314, "cache_read" => 61696, "output" => 91} = usage(actions)
    refute :close_input in actions
    assert {%{phase: :closed}, [:close_input | _]} = Turn.handle(state, :finish_timeout)
  end

  test "resume takes the old turn's snapshot as its start, even without a saved baseline" do
    id =
      frames("resume.seed")
      |> Enum.find(&(&1["type"] == "thread.started"))
      |> Map.fetch!("thread_id")

    {state, actions} = replay("resume", fresh(id, nil))
    assert state.thread_id == id

    assert Enum.any?(
             actions,
             &match?(
               {:write, %{method: "thread/resume", params: %{threadId: ^id, excludeTurns: true}}},
               &1
             )
           )

    assert {:text, "CODEX_EXEC_SEED"} in actions
    assert %{"ordinary_input" => 16362, "cache_read" => 11520, "output" => 9} = usage(actions)

    seed =
      frames("resume.seed")
      |> Enum.find(&(&1["type"] == "turn.completed"))
      |> Map.fetch!("usage")
      |> Usage.codex()

    stream =
      Enum.reject(frames("resume"), fn frame ->
        match?(
          %{
            "method" => "thread/tokenUsage/updated",
            "params" => %{"tokenUsage" => %{"total" => %{"outputTokens" => 18}}}
          },
          frame
        )
      end)

    {_, actions} =
      Enum.reduce([:start | stream], {fresh(id, seed), []}, fn frame, {state, actions} ->
        {state, next} = Turn.handle(state, frame)
        {state, actions ++ next}
      end)

    assert %{"ordinary_input" => 16362, "cache_read" => 11520, "output" => 9} = usage(actions)
  end

  @tag spec: ["clay.agent_runtime.codex_turn", "clay.agent_runtime.stop"]
  test "Stop during the recorded shell call interrupts the active turn and keeps the following usage" do
    {state, actions} =
      Enum.reduce([:start | frames("interrupt")], {fresh(), []}, fn frame, {state, actions} ->
        {state, next} = Turn.handle(state, frame)

        if match?(
             %{
               "method" => "item/started",
               "params" => %{"item" => %{"type" => "commandExecution"}}
             },
             frame
           ) do
          {state, stop} = Turn.handle(state, :interrupt)
          {state, actions ++ next ++ stop}
        else
          {state, actions ++ next}
        end
      end)

    assert state.stopping

    assert {:write,
            %{
              method: "turn/interrupt",
              params: %{threadId: state.thread_id, turnId: state.turn_id},
              id: 6
            }} in actions

    assert :interrupted in actions
    assert {:done, nil} in actions
    assert %{"ordinary_input" => 18624, "cache_read" => 57472, "output" => 171} = usage(actions)

    assert Enum.find_index(actions, &match?({:write, %{method: "turn/interrupt"}}, &1)) <
             Enum.find_index(actions, &match?(:interrupted, &1))
  end

  @tag spec: ["clay.agent_runtime.codex_turn", "clay.agent_runtime.tools_required"]
  test "the recorded failed MCP startup ends before a turn or new session" do
    {state, actions} = replay("broken")
    assert state.phase == :closed
    assert {:codex_error, Clay.Agent.Backend.tools_missing()} in actions
    assert :close_input in actions
    refute Enum.any?(actions, &match?({:write, %{method: "turn/start"}}, &1))
    refute Enum.any?(actions, &match?({:session, _}, &1))
    refute Enum.any?(actions, &match?({:usage, _, _}, &1))
  end

  test "requests always get an error, structured failures preserve sessions, and unrelated turns stay silent" do
    {state, _} = replay("resume", fresh("saved"))

    for id <- ["request", 99], method <- ["unknown", "item/commandExecution/requestApproval"] do
      assert {^state, [{:write, %{id: ^id, error: %{code: -32601}}}]} =
               Turn.handle(state, %{"id" => id, "method" => method})
    end

    assert {^state, []} =
             Turn.handle(state, %{
               "method" => "item/agentMessage/delta",
               "params" => %{
                 "threadId" => "other",
                 "turnId" => state.turn_id,
                 "delta" => "ignored"
               }
             })

    for code <- ["unauthorized", "usageLimitExceeded", "contextWindowExceeded"] do
      frame = %{
        "method" => "turn/completed",
        "params" => %{
          "threadId" => state.thread_id,
          "turn" => %{
            "id" => state.turn_id,
            "status" => "failed",
            "error" => %{"message" => "bad", "codexErrorInfo" => code}
          }
        }
      }

      assert {_, [{:codex_error, _} | _]} = Turn.handle(%{state | phase: :running}, frame)
    end

    assert {%{session: nil}, [{:codex_error, "unknown session"} | _]} =
             Turn.handle(fresh(), %{
               "id" => 4,
               "error" => %{"code" => -32600, "message" => "unknown session"}
             })
  end

  test "a missing resume closes the old input before requesting the stale-session retry" do
    frame = @fixtures |> Path.join("missing-resume.json") |> File.read!() |> Jason.decode!()
    {state, actions} = Turn.handle(%{fresh("saved") | phase: :thread}, frame)
    assert state.phase == :closed
    assert [:close_input, {:timer, :exit_timeout, 2_000}, {:done, message}] = actions
    assert Clay.Agent.Backend.stale_session?(message)

    assert {_, [{:codex_error, ^message} | _]} = Turn.handle(fresh(), frame)
    assert {_, [{:codex_error, ^message} | _]} = Turn.handle(fresh("saved"), %{frame | "id" => 1})
  end

  test "reasoning fragments stay silent while the completed summary remains one note" do
    {state, _} = replay("fresh")
    params = %{"threadId" => state.thread_id, "turnId" => state.turn_id, "delta" => "fragment"}

    assert {^state, []} =
             Turn.handle(state, %{
               "method" => "item/reasoning/summaryTextDelta",
               "params" => params
             })

    params = Map.put(params, "item", %{"type" => "reasoning", "summary" => ["Full summary."]})
    {_, actions} = Turn.handle(state, %{"method" => "item/completed", "params" => params})
    assert {:thought, "Full summary."} in actions
  end

  test "late Codex timers retain the idle shutdown timeout" do
    idle = %{
      slug: Ecto.UUID.generate(),
      queue: [],
      activity: nil,
      port: nil,
      guard: nil,
      screening: nil,
      routing: nil,
      codex: nil
    }

    assert {:noreply, ^idle, 1_800_000} =
             Clay.Agent.handle_info({:codex_event, make_ref(), :exit_timeout}, idle)

    closed = %{idle | codex: %{phase: :closed}}

    assert {:noreply, ^closed, 1_800_000} =
             Clay.Agent.handle_info({:codex_event, nil, :finish_timeout}, closed)
  end

  test "startup, early Stop, reroutes and shutdown stay bounded" do
    {state, _} = Turn.handle(fresh(), :start)
    assert {%{phase: :closed}, [{:codex_error, _} | _]} = Turn.handle(state, :startup_timeout)
    assert {closed, [{:done, nil}, :close_input | _]} = Turn.handle(state, :interrupt)
    assert {^closed, [:terminate]} = Turn.handle(closed, :exit_timeout)

    for code <- [0, 1, 127] do
      assert {%{phase: :closed}, [{:codex_error, message} | _]} =
               Turn.handle(state, {:exit, code})

      assert message =~ ":exec"
    end

    {state, _} = replay("fresh")

    reroute = %{
      "method" => "model/rerouted",
      "params" => %{
        "threadId" => state.thread_id,
        "turnId" => state.turn_id,
        "toModel" => "resolved-model"
      }
    }

    assert {_, [{:runtime, %{model: "resolved-model"}}]} = Turn.handle(state, reroute)
    final = %{"id" => 7, "result" => %{}}
    assert {%{phase: :closed}, [:close_input | _]} = Turn.handle(state, final)
  end

  test "the methods Clay uses exist in the recorded stable 0.166.0 protocol" do
    index =
      @fixtures
      |> Path.join("method-index-0.166.0.json")
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("stable")

    for method <-
          ~w(initialize account/read account/rateLimits/read thread/start thread/resume turn/start turn/steer turn/interrupt),
        do: assert(method in index["ClientRequest"])

    for method <-
          ~w(item/agentMessage/delta item/started item/completed thread/tokenUsage/updated model/rerouted mcpServer/startupStatus/updated turn/completed error),
        do: assert(method in index["ServerNotification"])

    assert Codex.decode(%{"type" => "turn.started"}) == [{:phase, :waiting}]
  end

  # Replays a recording until `stop?` holds for a frame, which stays unplayed.
  defp replay_until(name, stop?) do
    {played, rest} = Enum.split_while([:start | frames(name)], &(not stop?.(&1)))
    state = Enum.reduce(played, fresh(), &elem(Turn.handle(&2, &1), 0))
    {state, rest}
  end

  defp started?(frame),
    do: match?(%{"id" => 5}, frame) or match?(%{"method" => "turn/started"}, frame)

  defp flat, do: [%{type: "text", text: "make it flat", text_elements: []}]

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "input sent before turn/start goes joins the turn's own input" do
    {state, [_ | _]} = Turn.handle(fresh(), :start)
    assert {joined, []} = Turn.handle(state, {:steer, flat(), "early"})

    # A turn stopped before turn/start goes never had it, so Clay sends it next.
    {_, stopped} = Turn.handle(joined, :interrupt)
    refute {:steered, "early"} in stopped

    {before, [started | _]} = Enum.split_while(frames("fresh"), &(not started?(&1)))

    {state, actions} =
      Enum.reduce(before, {joined, []}, fn frame, {state, actions} ->
        {state, next} = Turn.handle(state, frame)
        {state, actions ++ next}
      end)

    assert [input] =
             for({:write, %{method: "turn/start", params: %{input: input}}} <- actions, do: input)

    assert [%{type: "text", text: "hello"}, %{type: "text", text: "make it flat"}] = input
    refute {:steered, "early"} in actions

    {_, at_start} = Turn.handle(state, started)
    assert {:steered, "early"} in at_start
    refute Enum.any?(actions ++ at_start, &match?({:write, %{method: "turn/steer"}}, &1))
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "a running turn takes input through turn/steer and says whether Codex took it" do
    {state, [frame | _]} =
      replay_until(
        "interrupt",
        &match?(
          %{"method" => "item/started", "params" => %{"item" => %{"type" => "commandExecution"}}},
          &1
        )
      )

    assert state.phase == :running and is_binary(state.turn_id)
    assert Turn.steerable?(state)

    assert {state, [{:write, request}]} = Turn.handle(state, {:steer, flat(), "r1"})

    assert %{id: "steer:r1", method: "turn/steer", params: params} = request
    assert params == %{threadId: state.thread_id, expectedTurnId: state.turn_id, input: flat()}

    assert {_, [{:steered, "r1"}]} =
             Turn.handle(state, %{"id" => "steer:r1", "result" => %{"turnId" => state.turn_id}})

    assert {_, [{:steer_refused, "r1"}]} =
             Turn.handle(state, %{"id" => "steer:r1", "error" => %{"message" => "no active turn"}})

    # The recording goes on unchanged after a steer.
    assert {%{phase: :running}, _} = Turn.handle(state, frame)
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "input sent while turn/start waits for its id goes as turn/steer once the id arrives" do
    {state, [frame | _]} = replay_until("fresh", &started?/1)
    assert state.phase == :starting
    assert {state, []} = Turn.handle(state, {:steer, flat(), "r2"})

    {state, actions} = Turn.handle(state, frame)

    assert [%{id: "steer:r2", params: %{expectedTurnId: turn, input: input}}] =
             for({:write, %{method: "turn/steer"} = request} <- actions, do: request)

    assert turn == state.turn_id and input == flat()
  end

  @tag spec: "clay.agent_runtime.mid_turn_input"
  test "a turn that is stopping or finished refuses input, so it starts the next turn" do
    {state, [frame | _]} = replay_until("fresh", &started?/1)
    {stopping, _} = Turn.handle(state, :interrupt)
    refute Turn.steerable?(stopping)
    assert {_, [{:steer_refused, "late"}]} = Turn.handle(stopping, {:steer, flat(), "late"})

    # Input that waited for the id is refused when Stop came first.
    {waiting, []} = Turn.handle(state, {:steer, flat(), "queued"})
    {waiting, _} = Turn.handle(waiting, :interrupt)
    {_, actions} = Turn.handle(waiting, frame)
    assert {:steer_refused, "queued"} in actions

    {finished, _} = replay("fresh")
    refute Turn.steerable?(finished)
    assert {_, [{:steer_refused, "done"}]} = Turn.handle(finished, {:steer, flat(), "done"})
  end
end
