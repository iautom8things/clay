defmodule Clay.Export.Seams do
  @moduledoc "Expected seam placement from a part's print extras, before slicing."

  alias Clay.Scene.Object

  @doc "A seam note for printability, including plans that need a viewing-angle check."
  def text(%Object{id: id, print: print}) do
    extras = field(field(print, "extras"), "print_extras")
    seam = field(extras, "seam")

    case plan(seam, field(extras, "settings")) do
      :missing ->
        "#{id}: no seam plan. Look at the assembled front, iso and back, then use print_extras to choose a hidden line before export."

      :invalid ->
        "#{id}: invalid seam plan. Use print_extras to choose the hidden line and record its viewing-angle reason again."

      {:ok, position, note} ->
        caution =
          case position do
            "random" -> " Random scatters starts across visible walls."
            "nearest" -> " Nearest may move the seam between layers."
            "back" -> " Back means bed +Y after print rotation and plate packing."
            _ -> ""
          end

        "#{id}: expected #{position} seams. #{note}#{caution} This is a plan, not measured G-code or a physical print."
    end
  end

  defp plan(seam, settings) when seam in [nil, %{}] do
    case field(settings, "seam_position") do
      nil -> :missing
      position -> checked_plan(position, "No viewing-angle reason recorded.")
    end
  end

  defp plan(%{"position" => position, "note" => note}, _settings),
    do: checked_plan(position, note)

  defp plan(_seam, _settings), do: :invalid

  defp checked_plan(position, note)
       when position in ~w(nearest aligned back random) and is_binary(note) do
    if String.trim(note) == "", do: :invalid, else: {:ok, position, note}
  end

  defp checked_plan(_position, _note), do: :invalid

  defp field(%{} = map, key), do: Map.get(map, key)
  defp field(_value, _key), do: nil

  @doc "Adds the seam plan to the geometric check without changing its verdict."
  def annotate(result, part) do
    note = text(part)

    result
    |> Map.put("seam", note)
    |> Map.update(
      "summary",
      note,
      &Enum.join(Enum.reject([&1, note], fn s -> s in [nil, ""] end), "\n")
    )
  end
end
