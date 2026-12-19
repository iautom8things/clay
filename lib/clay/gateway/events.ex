defmodule Clay.Gateway.Events do
  @moduledoc "Incremental bounded Responses SSE parsing for terminal usage."

  def new, do: %{buffer: "", terminal: nil, invalid?: false}

  def push(%{invalid?: true} = state, _), do: state

  def push(state, bytes) do
    parts = Regex.split(~r/\r?\n\r?\n/, state.buffer <> bytes)
    {frames, [buffer]} = Enum.split(parts, -1)

    if byte_size(buffer) > 2_000_000 do
      %{state | invalid?: true, buffer: "", terminal: nil}
    else
      Enum.reduce(frames, %{state | buffer: buffer}, &frame/2)
    end
  end

  defp frame(_frame, %{invalid?: true} = state), do: state

  defp frame(frame, state) when byte_size(frame) > 2_000_000,
    do: %{state | invalid?: true, terminal: nil}

  defp frame(frame, state) do
    data =
      frame
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "data:"))
      |> Enum.map(&(&1 |> String.replace_prefix("data:", "") |> String.trim_leading()))
      |> Enum.join("\n")

    case Jason.decode(data) do
      {:ok, %{"type" => type, "response" => response}}
      when type in ~w(response.completed response.incomplete response.failed) ->
        if state.terminal == nil,
          do: %{state | terminal: response},
          else: %{state | invalid?: true, terminal: nil}

      _ ->
        state
    end
  end
end
