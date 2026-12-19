defmodule Clay.Agent.Activity do
  @moduledoc """
  What the agent is doing this moment, for the running turn's line in the
  chat (DESIGN.md 6.2): waiting on the model, thinking, writing a tool call's
  input as it streams (a file, line by line), running one or more concurrent
  tools, replying, or waiting out a failed model request. `Clay.Agent` builds
  it from the backend's actions and broadcasts `view/1` as `{:agent_activity, view}`;
  it is never saved.

  It also keeps the end of what a streaming tool call writes, so the
  narrator (`Clay.Agent.Narrator`) can say what the file is becoming before
  the call ends.
  """

  @keep 4000
  @max_calls 16

  defstruct phase: :waiting,
            since: nil,
            tokens: nil,
            tool: nil,
            target: nil,
            lines: 0,
            noted: 0,
            head: "",
            tail: "",
            retry: nil,
            calls: [],
            call_seq: 0

  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{since: now()}

  @doc "The activity after one backend action; actions it has no use for leave it as it is."
  def apply(%__MODULE__{} = a, {:phase, :waiting}),
    do: %{
      a
      | phase: :waiting,
        since: now(),
        tool: nil,
        target: nil,
        retry: nil,
        calls: settle_unbound(a.calls)
    }

  def apply(%__MODULE__{phase: :thinking} = a, {:thinking, tokens}), do: %{a | tokens: tokens}

  def apply(%__MODULE__{} = a, {:thinking, tokens}),
    do: %{
      a
      | phase: :thinking,
        since: now(),
        tokens: tokens,
        retry: nil,
        calls: settle_unbound(a.calls)
    }

  def apply(%__MODULE__{} = a, {:writing, tool}),
    do: %{
      a
      | phase: :writing,
        since: now(),
        tool: tool,
        target: nil,
        lines: 0,
        noted: 0,
        head: "",
        tail: ""
    }

  def apply(%__MODULE__{phase: :writing} = a, {:input, json}) do
    head = if byte_size(a.head) < 512, do: a.head <> json, else: a.head
    tail = a.tail <> json

    tail =
      if byte_size(tail) > @keep * 2,
        do: binary_part(tail, byte_size(tail) - @keep, @keep),
        else: tail

    %{
      a
      | head: head,
        tail: tail,
        target: a.target || target(head),
        lines: a.lines + count_newlines(json)
    }
  end

  def apply(%__MODULE__{} = a, {:tool, name, summary}) do
    ts = now()
    seq = a.call_seq + 1

    call = %{
      "id" => "call-#{seq}",
      "bound" => false,
      "tool" => name,
      "target" => truncate(summary, 120),
      "state" => "running",
      "started_at" => ts,
      "ended_at" => nil,
      "error" => nil
    }

    %{
      a
      | phase: :running,
        since: ts,
        tool: name,
        target: summary,
        retry: nil,
        call_seq: seq,
        calls: trim_calls(a.calls ++ [call])
    }
  end

  def apply(%__MODULE__{} = a, {:tool_open, id}) when is_binary(id) do
    calls =
      case Enum.reverse(a.calls) do
        [%{"bound" => false, "state" => "running"} = latest | rest] ->
          Enum.reverse([%{latest | "id" => id, "bound" => true} | rest])

        _ ->
          a.calls
      end

    %{a | calls: calls}
  end

  def apply(%__MODULE__{} = a, {:tool_closed, id}) when is_binary(id) do
    ts = now()

    calls =
      Enum.map(a.calls, fn
        %{"id" => ^id, "state" => "running"} = call ->
          %{call | "state" => "done", "ended_at" => ts}

        call ->
          call
      end)

    sync_running_tool(%{a | calls: calls})
  end

  def apply(%__MODULE__{} = a, {:tool_failed, id}) when is_binary(id),
    do: __MODULE__.apply(a, {:tool_failed, id, nil})

  def apply(%__MODULE__{} = a, {:tool_failed, id, error}) when is_binary(id) do
    ts = now()
    msg = if is_binary(error) and error != "", do: truncate(error, 160), else: nil

    calls =
      Enum.map(a.calls, fn
        %{"id" => ^id} = call ->
          %{call | "state" => "failed", "ended_at" => call["ended_at"] || ts, "error" => msg}

        call ->
          call
      end)

    sync_running_tool(%{a | calls: calls})
  end

  def apply(%__MODULE__{} = a, {:denied, tool, reason}) when is_binary(tool) do
    ts = now()
    msg = truncate(reason || "Denied", 160)

    {calls, _matched} =
      Enum.map_reduce(Enum.reverse(a.calls), false, fn
        %{"tool" => ^tool, "state" => "running"} = call, false ->
          {%{call | "state" => "failed", "ended_at" => ts, "error" => msg}, true}

        call, matched ->
          {call, matched}
      end)

    sync_running_tool(%{a | calls: Enum.reverse(calls)})
  end

  def apply(%__MODULE__{phase: :replying} = a, {:delta, _}), do: a

  def apply(%__MODULE__{} = a, {:delta, _}),
    do: %{a | phase: :replying, since: now(), calls: settle_unbound(a.calls)}

  def apply(%__MODULE__{} = a, {:retry, retry}), do: %{a | phase: :retrying, retry: retry}

  def apply(%__MODULE__{} = a, _action), do: a

  @doc """
  When a streaming file has grown enough to say something new about it: at
  25 lines, then every 100. Returns `{excerpt, activity}` with the end of
  what it wrote so far, or nil.
  """
  def milestone(%__MODULE__{phase: :writing, lines: lines, noted: noted} = a)
      when (noted == 0 and lines >= 25) or (noted > 0 and lines - noted >= 100) do
    {unescape(a.tail), %{a | noted: lines}}
  end

  def milestone(_activity), do: nil

  @doc "The map the page draws (`ClayWeb.Chat.Turn.detail/2`); `since` is unix ms."
  def view(%__MODULE__{} = a) do
    %{
      "phase" => Atom.to_string(a.phase),
      "since" => a.since,
      "tokens" => a.tokens,
      "tool" => a.tool,
      "target" => a.target,
      "lines" => a.lines,
      "attempt" => a.retry && a.retry[:attempt],
      "max" => a.retry && a.retry[:max],
      "calls" => Enum.map(a.calls, &Map.delete(&1, "bound"))
    }
  end

  @doc "Whether two views differ in more than their counts, so the page should hear now."
  def changed?(nil, _view), do: true
  def changed?(old, new), do: Map.drop(old, ~w(tokens lines)) != Map.drop(new, ~w(tokens lines))

  defp sync_running_tool(%__MODULE__{} = a) do
    case Enum.reverse(a.calls) |> Enum.find(&(&1["state"] == "running")) do
      %{"tool" => tool, "target" => target, "started_at" => since} ->
        %{a | phase: :running, tool: tool, target: target, since: since}

      nil ->
        a
    end
  end

  defp settle_unbound(calls) do
    ts = now()

    Enum.map(calls, fn
      %{"bound" => false, "state" => "running"} = call ->
        %{call | "state" => "done", "ended_at" => ts}

      call ->
        call
    end)
  end

  defp trim_calls(calls) when length(calls) <= @max_calls, do: calls

  defp trim_calls(calls) do
    # Keep all currently running calls and drop the oldest settled calls first.
    {running, settled} = Enum.split_with(calls, &(&1["state"] == "running"))
    keep_settled = max(@max_calls - length(running), 0)
    kept_settled = Enum.take(settled, -keep_settled)

    Enum.filter(calls, fn call -> call in running or call in kept_settled end)
  end

  defp truncate(nil, _max), do: nil
  defp truncate(str, max) when is_binary(str), do: String.slice(str, 0, max)
  defp truncate(other, max), do: other |> to_string() |> String.slice(0, max)

  # The file a Write or Edit names leads its input: {"file_path": "/…/bat.scad", …
  defp target(head) do
    case Regex.run(~r/"file_path"\s*:\s*"([^"]+)"/, head) do
      [_, path] -> Path.basename(path)
      _ -> nil
    end
  end

  # A file's newlines arrive escaped inside the JSON string.
  defp count_newlines(json), do: length(:binary.matches(json, "\\n"))

  defp unescape(json) do
    json
    |> String.replace("\\n", "\n")
    |> String.replace("\\t", "  ")
    |> String.replace("\\\"", "\"")
    |> String.replace("\\\\", "\\")
  end

  defp now, do: System.system_time(:millisecond)
end
