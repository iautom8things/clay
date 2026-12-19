defmodule Clay.Assembly.Echo do
  @moduledoc """
  Reads what the generated library echoes during a render:

      ECHO: clay_anchor = ["pocket", [0, 0, 2.4], [0, 0, 0]]
      ECHO: clay_uses = ["negative", "tape"]
      ECHO: clay_missing_negative = "tape"
  """

  alias Clay.Scene.Math

  @line ~r/^ECHO: (clay_[a-z_]+) = (.*)$/

  @doc """
  `%{anchors: %{name => matrix16}, uses: [{kind, id}], missing: [{kind, id}], problems: [text]}`.
  `uses` keeps first-seen order without duplicates.
  """
  def parse(lines) do
    acc = %{anchors: %{}, uses: [], missing: [], problems: []}

    lines
    |> Enum.reduce(acc, fn line, acc ->
      case Regex.run(@line, line) do
        [_, name, raw] -> add(acc, name, decode(raw), line)
        _ -> acc
      end
    end)
    |> Map.update!(:uses, &(&1 |> Enum.reverse() |> Enum.uniq()))
    |> Map.update!(:missing, &(&1 |> Enum.reverse() |> Enum.uniq()))
    |> Map.update!(:problems, &Enum.reverse/1)
  end

  defp add(acc, "clay_anchor", {:ok, [name, at, rot]}, _line) when is_binary(name) do
    if vec3?(at) and vec3?(rot),
      do:
        put_in(acc, [:anchors, name], Math.from_transform(%{"translate" => at, "rotate" => rot})),
      else: problem(acc, "anchor #{inspect(name)}: position and rotation must be 3 numbers each")
  end

  defp add(acc, "clay_uses", {:ok, [kind, id]}, _line) when is_binary(kind) and is_binary(id),
    do: Map.update!(acc, :uses, &[{kind, id} | &1])

  defp add(acc, "clay_missing_" <> kind, {:ok, id}, _line) when is_binary(id),
    do: Map.update!(acc, :missing, &[{kind, id} | &1])

  defp add(acc, "clay_anchor", _bad, line), do: problem(acc, "couldn't read #{line}")
  defp add(acc, _name, _value, _line), do: acc

  defp problem(acc, text), do: Map.update!(acc, :problems, &[text | &1])

  # OpenSCAD prints values almost as JSON; `undef` is the one word JSON lacks.
  # `inf`, `nan` and strings with quotes in them don't parse and are skipped.
  defp decode(raw), do: raw |> String.replace(~r/\bundef\b/, "null") |> Jason.decode()

  defp vec3?([a, b, c]), do: is_number(a) and is_number(b) and is_number(c)
  defp vec3?(_), do: false

  @doc "Echo lines worth showing a person or an agent: everything except the bookkeeping."
  def visible(lines),
    do:
      Enum.reject(
        lines,
        &String.starts_with?(&1, ["ECHO: clay_uses =", "ECHO: clay_laser_layer ="])
      )
end
