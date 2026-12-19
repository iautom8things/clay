defmodule Clay.Guide.Context do
  @moduledoc """
  What the guide needs to know about a scene, gathered once: object names and
  roles, each hardware object's catalog facts (kind, short label, copies, tool,
  install notes, the part that grips it), and the joints by object.
  """

  alias Clay.Scene

  @gripping ~w(tap pilot thread insert trap slot press glue captive)

  defstruct objects: %{}, hardware: %{}, joints: %{}, by_object: %{}, ground: []

  @type t :: %__MODULE__{
          objects: %{String.t() => map()},
          hardware: %{String.t() => map()},
          joints: %{String.t() => map()},
          by_object: %{String.t() => [map()]},
          ground: [String.t()]
        }

  @doc "Hole features that grip the hardware (it is fixed to that part)."
  def gripping, do: @gripping

  @doc """
  The context of `scene`, with copies and labels from the render's `manifest`
  (may be nil) and ground from the mechanics `report` (may be nil).
  """
  @spec new(Scene.t(), map() | nil, map() | nil) :: t()
  def new(%Scene{} = scene, manifest, report) do
    rows = Map.new((manifest || %{})["objects"] || [], &{&1["id"], &1})

    objects =
      Map.new(scene.objects, fn o ->
        {o.id,
         %{
           id: o.id,
           name: o.name || o.id,
           role: o.role,
           parent: o.parent,
           moves: match?(%{"frames" => [_, _ | _]}, rows[o.id]),
           test: get_in(Map.get(o, :print) || %{}, ["test"]) == true
         }}
      end)

    hardware =
      for o <- scene.objects, o.role == "hardware", into: %{} do
        {o.id, hardware_facts(o, rows[o.id])}
      end

    joints = Map.new(scene.joints || [], &{&1["id"], &1})

    by_object =
      Enum.reduce(scene.joints || [], %{}, fn j, acc ->
        acc
        |> Map.update(j["a"], [j], &(&1 ++ [j]))
        |> Map.update(j["b"], [j], &(&1 ++ [j]))
        |> then(fn acc ->
          Enum.reduce(j["hardware"] || [], acc, &Map.update(&2, &1, [j], fn l -> l ++ [j] end))
        end)
      end)

    ground =
      for id <- (report || %{})["ground"] || [],
          objects[id] && objects[id].role == "context",
          do: id

    %__MODULE__{
      objects: objects,
      hardware: hardware,
      joints: joints,
      by_object: by_object,
      ground: ground
    }
  end

  defp hardware_facts(o, row) do
    source = o.source || %{}
    item = catalog_item(source["item"]) || %{}
    len = source["length"] || item["length_default"]
    holes = o |> Map.get(:holes) |> Kernel.||(%{})
    count = copies(row)

    %{
      id: o.id,
      name: o.name,
      item_id: source["item"],
      kind: item["kind"] || guess_kind(source["item"]),
      length: len,
      count: count,
      label: get_in(row || %{}, ["hardware", "label"]) || label(source, count),
      short: short(item, source, len),
      tool: tool_name(item["tool"]),
      notes: item["install"] || item["notes"],
      holes: holes,
      parent: o.parent,
      captive: "captive" in Map.values(holes),
      glued: glued?(item, source, holes),
      into: into(row),
      part:
        Enum.find_value(holes, fn {part, f} -> f in ~w(insert captive) && part end) ||
          (glued?(item, source, holes) &&
             Enum.find_value(holes, fn {part, f} -> f in ~w(glue press) && part end)) ||
          o.parent
    }
  end

  # A magnet glued or pressed into its part goes in before the part goes on, like an insert.
  defp glued?(item, source, holes),
    do:
      (item["kind"] || guess_kind(source["item"])) == "magnet" and
        Enum.any?(Map.values(holes), &(&1 in ~w(glue press)))

  # The way it goes into its hole: down its own Z (2.2), in the world.
  defp into(%{"matrix" => [_, _, z0, _, _, _, z1, _, _, _, z2 | _]}),
    do: Enum.map([z0, z1, z2], &(-&1 * 1.0))

  defp into(_), do: nil

  defp copies(%{"hardware" => %{"count" => n}}) when is_integer(n), do: n
  defp copies(%{"instances" => [_ | _] = list}), do: length(list)
  defp copies(_), do: 1

  defp catalog_item(nil), do: nil

  defp catalog_item(id), do: Clay.Hardware.item(id)

  defp label(source, count), do: Clay.Hardware.label(source, count)

  # "M3 x 12", "#8 x 1-1/4 in", "3 x 40 mm", "6x3 magnet": what the title and the chips call it.
  defp short(%{"size" => size} = item, _source, len) when is_binary(size) and is_number(len) do
    label = length_label(item, len)

    case String.trim_trailing(size, " mm") do
      ^size -> "#{size} x #{String.replace_suffix(label, " mm", "")}"
      bare -> "#{bare} x #{label}"
    end
  end

  defp short(%{"title" => title, "kind" => kind}, _source, _len)
       when kind in ~w(insert nut washer),
       do: lower_first(title)

  defp short(%{"title" => title}, _source, _len), do: lower_first(title)
  defp short(_item, source, _len), do: source["item"] || "hardware"

  defp length_label(item, len), do: Clay.Hardware.length_label(item, len)

  defp tool_name(%{"name" => name}), do: name
  defp tool_name(name) when is_binary(name), do: name
  defp tool_name(_), do: nil

  defp guess_kind(nil), do: nil

  defp guess_kind(id) do
    cond do
      String.starts_with?(id, "wood") -> "wood_screw"
      String.ends_with?(id, "_insert") -> "insert"
      String.starts_with?(id, "magnet") -> "magnet"
      String.ends_with?(id, ~w(_nut)) -> "nut"
      String.ends_with?(id, ~w(_washer)) -> "washer"
      String.starts_with?(id, "bearing") -> "bearing"
      String.starts_with?(id, ~w(dowel filament)) -> "pin"
      String.starts_with?(id, "spring") -> "spring"
      true -> "screw"
    end
  end

  ## Queries

  @doc "True for a part or hardware object the user puts together (not a test print)."
  def assembled?(ctx, id) do
    case ctx.objects[id] do
      %{role: role, test: false} when role in ~w(part hardware) -> true
      _ -> false
    end
  end

  def hardware?(ctx, id), do: Map.has_key?(ctx.hardware, id)
  def hardware(ctx, id), do: ctx.hardware[id]
  def joints_of(ctx, id), do: Map.get(ctx.by_object, id, [])
  def parent(ctx, id), do: ctx.objects[id] && ctx.objects[id].parent
  def name(ctx, id), do: (ctx.objects[id] && ctx.objects[id].name) || id

  @doc "True when the object has a motion path (the manifest has its frames)."
  def moves?(ctx, id), do: match?(%{moves: true}, ctx.objects[id])

  @doc ~S|"the seed tray": the object's name for a sentence, without asides in brackets.|
  def the(ctx, id) do
    name = ctx |> name(id) |> String.replace(~r/\s*\([^)]*\)/, "") |> String.trim()
    if String.match?(name, ~r/^the /i), do: name, else: "the " <> lower_first(name)
  end

  @doc "Lowercases the first letter unless the word is an acronym (M3, PCB)."
  def lower_first(<<a::utf8, b::utf8, rest::binary>> = s) do
    if String.upcase(<<b::utf8>>) == <<b::utf8>> and String.downcase(<<b::utf8>>) != <<b::utf8>>,
      do: s,
      else: String.downcase(<<a::utf8>>) <> <<b::utf8>> <> rest
  end

  def lower_first(s), do: s
end
