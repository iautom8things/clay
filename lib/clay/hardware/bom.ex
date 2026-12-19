defmodule Clay.Hardware.Bom do
  @moduledoc """
  What to buy: one line per catalog item and length across every hardware
  object of a scene, counted over their copies, plus glue when a joint is
  glued, each with where to buy it (`Clay.Hardware.Sources`)
  (docs/ASSEMBLY.md 2.5).
  """

  alias Clay.{Hardware, Project, Scene}
  alias Clay.Hardware.Sources
  alias Clay.Scene.Object

  @glue %{
    "item" => "glue",
    "kind" => "consumable",
    "length" => nil,
    "title" => "Medium superglue (cyanoacrylate)",
    "buy" => "Medium-viscosity cyanoacrylate glue",
    "tool" => nil
  }

  @doc "`{:ok, lines}` for the project's scene, counting copies at the last render's anchors."
  @spec bom(Project.t()) :: {:ok, [map()]} | {:error, String.t()}
  def bom(%Project{} = project) do
    with {:ok, scene} <- Scene.read(project) do
      {:ok, lines(scene, Scene.cached_anchors(project))}
    end
  end

  @doc "The BOM lines of `scene` at `anchors`."
  @spec lines(Scene.t(), Scene.anchors()) :: [map()]
  def lines(%Scene{} = scene, anchors) do
    hardware =
      for %Object{role: "hardware", source: source} = o <- scene.objects,
          item = Hardware.item(source["item"]) do
        {o, item, length(Scene.instance_matrices(scene, o.id, anchors, 0))}
      end

    outdoor = outdoor?(scene)

    items =
      hardware
      |> Enum.group_by(fn {o, item, _n} ->
        {item["id"], Hardware.length_mm(o.source), params_key(item, o.source), exterior?(o, item)}
      end)
      |> Enum.map(fn {{_id, len, _params, exterior}, [{o, item, _} | _] = group} ->
        count = group |> Enum.map(&elem(&1, 2)) |> Enum.sum()
        buy = buy(item, o.source, exterior)

        %{
          "item" => item["id"],
          "kind" => item["kind"],
          "length" => len,
          "count" => count,
          "title" => Hardware.title(o.source),
          "buy" => buy,
          "tool" => item["tool"] && item["tool"]["name"],
          "objects" => Enum.map(group, &elem(&1, 0).id),
          "outdoor" => outdoor
        }
        |> Map.merge(Sources.pick(item, len, buy, count, outdoor))
      end)
      |> Enum.sort_by(&{kind_order(&1["kind"]), &1["item"], &1["length"] || 0})

    glued = for %{"type" => "glue", "id" => id} <- scene.joints, do: id

    if glued == [],
      do: items,
      else:
        items ++
          [
            @glue
            |> Map.merge(%{"count" => 1, "objects" => glued, "outdoor" => outdoor})
            |> Map.merge(Sources.pick(nil, nil, @glue["buy"], 1, outdoor))
          ]
  end

  @doc """
  True when the design goes outdoors: a hardware object's `name` says
  "exterior" or "outdoor" (the agent names them so, 2.1). Bambu's carbon
  steel screws aren't bought for such a design.
  """
  @spec outdoor?(Scene.t()) :: boolean()
  def outdoor?(%Scene{objects: objects}) do
    Enum.any?(objects, &(&1.role == "hardware" and outdoor_name?(&1.name)))
  end

  defp outdoor_name?(name), do: is_binary(name) and name =~ ~r/exterior|outdoor/i

  @kinds ~w(screw wood_screw nut washer insert magnet bearing pin spring)
  defp kind_order(kind), do: Enum.find_index(@kinds, &(&1 == kind)) || length(@kinds)

  defp params_key(%{"params" => %{}}, source), do: Hardware.params(source)
  defp params_key(_item, _source), do: nil

  defp exterior?(%Object{name: name}, %{"kind" => "wood_screw"}), do: outdoor_name?(name)

  defp exterior?(_o, _item), do: false

  defp buy(item, source, exterior) do
    label = Hardware.length_label(item, Hardware.length_mm(source)) || ""
    params = Hardware.params(source)

    text =
      Regex.replace(~r/\{([a-z_]+)\}/, item["buy"] || item["title"], fn whole, key ->
        cond do
          key == "label" -> label
          is_number(params[key]) -> Hardware.fmt(params[key] * 1.0)
          true -> whole
        end
      end)

    if exterior, do: String.replace(text, "wood screw", "exterior wood screw"), else: text
  end

  @doc """
  The BOM as plain text for the agent and the 3MF's description: a heading,
  one line per item with the objects it is for and, under it, where to buy
  it (`Clay.Hardware.Sources.buy_text/1`), then the tools.
  """
  @spec text([map()], String.t() | nil) :: String.t()
  def text(lines, title \\ nil)

  def text([], title), do: "No hardware to buy#{for_title(title)}."

  def text(lines, title) do
    items =
      Enum.map(lines, fn line ->
        "- #{line["count"]} × #{line["buy"]} (#{Enum.join(line["objects"], ", ")})" <>
          if(line["buy_from"], do: "\n  Buy: " <> Sources.buy_text(line), else: "") <>
          if(line["note"], do: "\n  Note: " <> line["note"], else: "")
      end)

    tools =
      case lines |> Enum.map(& &1["tool"]) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
        [] -> []
        tools -> ["Tools: #{Enum.join(tools, ", ")}."]
      end

    Enum.join(["Hardware to buy#{for_title(title)}:" | items] ++ tools, "\n")
  end

  defp for_title(nil), do: ""
  defp for_title(title), do: " for #{title}"
end
