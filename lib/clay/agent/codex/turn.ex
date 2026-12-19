defmodule Clay.Agent.Codex.Turn do
  @moduledoc "One app-server turn. Decoded frames in, state and actions out; no I/O."

  alias Clay.Agent.{Backend, Codex, Usage}
  alias Clay.Agent.Codex.AppServer

  # Phases before turn/start goes, when the person's input can still join it.
  @unstarted [:new, :initialize, :account, :limits, :thread, :mcp]

  def new(thread, input, choice, session, baseline) do
    %{
      phase: :new,
      thread: thread,
      input: input,
      choice: choice,
      session: session,
      thread_id: nil,
      turn_id: nil,
      ready: MapSet.new(),
      baseline: baseline,
      observed: false,
      stopping: false,
      retries: 0,
      # Input that joined turn/start (:joined) or waits for the turn's id.
      steers: []
    }
  end

  @doc "Whether the turn can still take the person's input (`steer/3`)."
  def steerable?(state),
    do: not state.stopping and state.phase in [:starting, :running | @unstarted]

  @doc """
  Adds the person's input to the turn. Before turn/start goes it joins the
  turn's input; a running turn gets it through turn/steer, and Codex reads it
  at its next step. `{:steered, ref}` says the turn took it and
  `{:steer_refused, ref}` that it didn't, so it must start the next turn.
  """
  def steer(state, input, ref) do
    cond do
      not steerable?(state) ->
        {state, [{:steer_refused, ref}]}

      state.phase in @unstarted ->
        {%{state | input: state.input ++ input, steers: state.steers ++ [{ref, :joined}]}, []}

      state.phase == :starting ->
        {%{state | steers: state.steers ++ [{ref, input}]}, []}

      true ->
        {state, [steer_request(state, ref, input)]}
    end
  end

  def handle(state, :start) do
    {%{state | phase: :initialize},
     [
       {:write, AppServer.initialize()},
       {:timer, :startup_timeout, 15_000}
     ]}
  end

  # Server requests always get an answer, even during shutdown.
  def handle(state, %{"id" => id, "method" => _}) do
    {state, [{:write, AppServer.unsupported(id)}]}
  end

  def handle(state, {:steer, input, ref}), do: steer(state, input, ref)
  def handle(state, %{"id" => "steer:" <> ref, "result" => _}), do: {state, [{:steered, ref}]}

  def handle(state, %{"id" => "steer:" <> ref, "error" => _}),
    do: {state, [{:steer_refused, ref}]}

  def handle(%{phase: :closed} = state, :exit_timeout), do: {state, [:terminate]}
  def handle(%{phase: :closed} = state, _event), do: {state, []}

  def handle(state, {:exit, code}) do
    fail(
      state,
      "Codex app-server exited before the turn ended (status #{code}). Update Codex or switch codex_transport to :exec."
    )
  end

  def handle(%{phase: phase} = state, :startup_timeout)
      when phase in [:initialize, :account, :limits, :thread, :mcp, :starting] do
    fail(
      state,
      if(phase == :mcp,
        do: Backend.tools_missing(),
        else:
          "Codex app-server didn't start in time. Update Codex or switch codex_transport to :exec."
      )
    )
  end

  def handle(%{phase: :finishing} = state, :finish_timeout), do: close(state)
  def handle(state, event) when is_atom(event) and event != :interrupt, do: {state, []}

  def handle(state, :interrupt) do
    state = %{state | stopping: true}

    cond do
      is_binary(state.turn_id) -> interrupt(state)
      state.phase == :starting -> {state, []}
      true -> close(state, [{:done, nil}])
    end
  end

  def handle(%{session: session} = state, %{"id" => 4, "error" => error})
      when is_binary(session) do
    {state, actions} = close(state)
    {state, actions ++ [{:done, error_message(error)}]}
  end

  def handle(state, %{"id" => id, "error" => error}) when id in [1, 4, 5] do
    fail(state, error_message(error))
  end

  def handle(%{phase: :initialize} = state, %{"id" => 1, "result" => result}) do
    if is_binary(result["userAgent"]) do
      {%{state | phase: :account},
       [{:write, %{method: "initialized"}}, request(2, "account/read", %{refreshToken: false})]}
    else
      fail(
        state,
        "Codex app-server returned an invalid handshake. Update Codex or switch codex_transport to :exec."
      )
    end
  end

  def handle(%{phase: :account} = state, %{"id" => 2} = frame) do
    account = get_in(frame, ["result", "account"])

    payer =
      case account do
        %{"type" => "chatgpt"} -> :plan
        %{"type" => "apiKey"} -> :api_key
        _ -> nil
      end

    {%{state | phase: :limits},
     [
       {:runtime, %{payer: payer}},
       request(3, "account/rateLimits/read", %{excludeResetCreditDetails: true})
     ]}
  end

  def handle(%{phase: :limits} = state, %{"id" => 3} = frame) do
    {state, actions} = start_thread(state)
    {state, plan(get_in(frame, ["result", "rateLimits"])) ++ actions}
  end

  def handle(%{phase: :thread} = state, %{
        "id" => 4,
        "result" => %{"thread" => %{"id" => id}, "model" => model} = result
      })
      when is_binary(id) and is_binary(model) do
    state = %{state | thread_id: id, phase: :mcp}
    {state, actions} = maybe_start(state)

    {state,
     [
       {:runtime, %{model: model, effort: state.choice.effort || result["reasoningEffort"]}}
       | actions
     ]}
  end

  def handle(%{phase: :thread} = state, %{"id" => 4}) do
    fail(
      state,
      "Codex app-server returned an invalid thread. Update Codex or switch codex_transport to :exec."
    )
  end

  def handle(state, %{
        "method" => "mcpServer/startupStatus/updated",
        "params" => %{"name" => "clay", "threadId" => id, "status" => status}
      }) do
    cond do
      is_nil(id) -> {state, []}
      state.thread_id && id != state.thread_id -> {state, []}
      status in ["failed", "cancelled"] -> fail(state, Backend.tools_missing())
      status == "ready" -> maybe_start(%{state | ready: MapSet.put(state.ready, id)})
      true -> {state, []}
    end
  end

  def handle(state, %{"id" => 5, "result" => %{"turn" => %{"id" => id}}}), do: started(state, id)

  def handle(state, %{
        "method" => "turn/started",
        "params" => %{"threadId" => thread, "turn" => %{"id" => id}}
      }) do
    if thread == state.thread_id, do: started(state, id), else: {state, []}
  end

  def handle(%{phase: :finishing} = state, %{"id" => 7} = frame) do
    close(state, plan(get_in(frame, ["result", "rateLimits"])))
  end

  def handle(state, %{"method" => "account/rateLimits/updated", "params" => params}),
    do: {state, plan(params["rateLimits"])}

  def handle(state, %{
        "method" => "thread/tokenUsage/updated",
        "params" => %{"threadId" => thread, "turnId" => turn, "tokenUsage" => %{"total" => total}}
      }) do
    counts = counts(total)

    cond do
      thread != state.thread_id ->
        {state, []}

      turn == state.turn_id and not is_nil(turn) ->
        valid =
          is_nil(state.baseline) or
            (counts && Enum.all?(state.baseline, fn {key, value} -> counts[key] >= value end))

        {%{state | observed: true}, [{:usage, {:session, state.baseline}, if(valid, do: counts)}]}

      not state.observed ->
        {%{state | baseline: counts}, []}

      true ->
        {state, []}
    end
  end

  def handle(state, %{
        "method" => "thread/settings/updated",
        "params" => %{"threadId" => thread, "threadSettings" => settings}
      }) do
    if thread == state.thread_id,
      do: {state, [{:runtime, %{model: settings["model"], effort: settings["effort"]}}]},
      else: {state, []}
  end

  def handle(state, %{
        "method" => "model/rerouted",
        "params" => %{"threadId" => thread, "turnId" => turn, "toModel" => model}
      }) do
    if current?(state, thread, turn),
      do: {state, [{:runtime, %{model: model}}]},
      else: {state, []}
  end

  def handle(state, %{
        "method" => method,
        "params" => %{"threadId" => thread, "turnId" => turn} = params
      }) do
    if current?(state, thread, turn), do: notification(state, method, params), else: {state, []}
  end

  def handle(state, %{
        "method" => "turn/completed",
        "params" => %{"threadId" => thread, "turn" => turn}
      }) do
    if current?(state, thread, turn["id"]) do
      events =
        case turn["status"] do
          "completed" -> [{:done, nil}]
          "interrupted" -> [:interrupted, {:done, nil}]
          _ -> [{:codex_error, error_message(turn["error"] || %{})}]
        end

      {%{state | phase: :finishing},
       events ++
         [
           request(7, "account/rateLimits/read", %{excludeResetCreditDetails: true}),
           {:timer, :finish_timeout, 1_000}
         ]}
    else
      {state, []}
    end
  end

  def handle(state, _frame), do: {state, []}

  defp maybe_start(%{phase: :mcp} = state) do
    if MapSet.member?(state.ready, state.thread_id) do
      params = %{threadId: state.thread_id, input: state.input}

      params =
        Enum.reduce(state.choice, params, fn {key, value}, params ->
          if value, do: Map.put(params, key, value), else: params
        end)

      {%{state | phase: :starting},
       [{:session, state.thread_id}, request(5, "turn/start", params)]}
    else
      {state, []}
    end
  end

  defp maybe_start(state), do: {state, []}

  defp start_thread(state) do
    {method, params} =
      if state.session,
        do:
          {"thread/resume",
           Map.merge(state.thread, %{threadId: state.session, excludeTurns: true})},
        else: {"thread/start", state.thread}

    {%{state | phase: :thread}, [request(4, method, params)]}
  end

  defp started(%{phase: :starting, steers: steers} = state, id) when is_binary(id) do
    state = %{state | phase: :running, turn_id: id, steers: []}
    {joined, waiting} = Enum.split_with(steers, &match?({_, :joined}, &1))
    joined = for {ref, :joined} <- joined, do: {:steered, ref}

    if state.stopping do
      {state, actions} = interrupt(state)
      {state, actions ++ joined ++ for({ref, _} <- waiting, do: {:steer_refused, ref})}
    else
      {state,
       [{:phase, :waiting} | joined] ++
         for({ref, input} <- waiting, do: steer_request(state, ref, input))}
    end
  end

  defp started(state, _id), do: {state, []}

  defp steer_request(state, ref, input),
    do:
      request("steer:" <> ref, "turn/steer", %{
        threadId: state.thread_id,
        expectedTurnId: state.turn_id,
        input: input
      })

  defp interrupt(state),
    do:
      {state, [request(6, "turn/interrupt", %{threadId: state.thread_id, turnId: state.turn_id})]}

  defp current?(state, thread, turn),
    do: thread == state.thread_id and turn == state.turn_id and not is_nil(turn)

  defp notification(state, "item/agentMessage/delta", %{"delta" => text}),
    do: {state, [{:delta, text}]}

  defp notification(state, method, %{"item" => item})
       when method in ["item/started", "item/completed"] do
    event = %{"type" => String.replace(method, "/", "."), "item" => legacy_item(item)}
    {state, [{:observe, event} | Codex.decode(event)]}
  end

  defp notification(state, "error", %{"willRetry" => true}) do
    state = %{state | retries: state.retries + 1}
    {state, [{:retry, %{attempt: state.retries, max: nil}}]}
  end

  # The terminal turn carries the final structured error and follows any usage.
  defp notification(state, _method, _params), do: {state, []}

  defp legacy_item(%{"type" => "agentMessage"} = item), do: Map.put(item, "type", "agent_message")
  defp legacy_item(%{"type" => "mcpToolCall"} = item), do: Map.put(item, "type", "mcp_tool_call")

  defp legacy_item(%{"type" => "commandExecution"} = item),
    do:
      item
      |> Map.put("type", "command_execution")
      |> Map.put("aggregated_output", item["aggregatedOutput"])

  defp legacy_item(%{"type" => "fileChange"} = item), do: Map.put(item, "type", "file_change")

  defp legacy_item(%{"type" => "reasoning", "summary" => summary} = item),
    do: Map.put(item, "text", Enum.join(summary, "\n"))

  defp legacy_item(item), do: item

  defp counts(total) do
    Usage.codex(%{
      "input_tokens" => total["inputTokens"],
      "cached_input_tokens" => total["cachedInputTokens"],
      "cache_write_input_tokens" => total["cacheWriteInputTokens"] || 0,
      "output_tokens" => total["outputTokens"]
    })
  end

  defp plan(limits) do
    case AppServer.plan_window(limits) do
      nil -> []
      plan -> [{:plan, plan}]
    end
  end

  defp error_message(error) do
    message =
      error["message"] ||
        "Codex app-server failed. Update Codex or switch codex_transport to :exec."

    cond do
      String.contains?(message, "required MCP servers failed to initialize") ->
        Backend.tools_missing()

      error["codexErrorInfo"] == "unauthorized" ->
        "Codex sign-in expired. Run codex login and send the message again."

      error["codexErrorInfo"] in ["usageLimitExceeded", "rateLimitExceeded"] ->
        "Codex reached its usage limit. Try again when your allowance resets."

      true ->
        message
    end
  end

  defp request(id, method, params), do: {:write, %{id: id, method: method, params: params}}
  defp fail(state, message), do: close(state, [{:codex_error, message}])

  defp close(state, actions \\ []),
    do: {%{state | phase: :closed}, actions ++ [:close_input, {:timer, :exit_timeout, 2_000}]}
end
