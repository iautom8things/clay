defmodule Clay.MCP.Tools.Hardware do
  @moduledoc """
  The hardware tools (docs/ASSEMBLY.md 2.7): `hardware_catalog` lists real
  screws, inserts, nuts, magnets and the rest with the holes they need;
  `add_hardware` places one in the scene, carves its holes, checks it and
  shows it; `bom` says what to buy and where.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.{Assembly, Hardware, Scene}
  alias Clay.Hardware.Check
  alias Clay.Scene.Object

  @kinds ~w(screw wood_screw insert nut washer magnet bearing pin spring)

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "hardware_catalog",
        "Real hardware Clay knows: metric and wood screws, heat-set inserts, nuts, washers, magnets, bearings, dowel and filament pins, springs. Each with stock lengths, the hole features a part can carve for it (clearance, counterbore, tap, insert, trap, pocket, ...) and the default pair, then the practice rules for joining printed parts. Read it before planning how parts are held together.",
        %{
          kind: %{type: "string", enum: @kinds, description: "Only this kind."},
          size: %{type: "string", description: "Only this size, e.g. M3, #8, 6x3, 608."}
        }
      ),
      tool(
        "add_hardware",
        "Place real hardware from the catalog in the scene: pinned to the part it mounts in, one copy per anchor when `anchor` ends in * (screw_* matches screw_1, screw_2, ... that the part publishes with clay_anchor). Its frame: +Z points out of the hole the way it came in; a screw's origin is under its head (a flat head's top), its tip at z = -length. Each part named in `holes` carves that feature where every copy sits, when the part subtracts clay_holes(). Renders, runs the fastener check for it, and returns a close look.",
        %{
          id: %{type: "string", description: "New object id, e.g. roof_l_screws."},
          item: %{
            type: "string",
            description: "Catalog item id, e.g. m3_shcs, m3_insert, magnet_6x3."
          },
          length: %{
            type: "number",
            description: "mm, one of the item's stock lengths (screws, pins)."
          },
          params: %{
            type: "object",
            description:
              "Parametric items only (spring_compression: od, wire, free_length, coils)."
          },
          parent: %{type: "string", description: "The part it is mounted in."},
          anchor: %{
            type: "string",
            description: "The parent's anchor, or a glob like screw_* for one copy per match."
          },
          transform: %{
            type: "object",
            description: "Offset from the anchor: {translate: [x,y,z], rotate: [rx,ry,rz]}."
          },
          holes: %{
            type: "object",
            description:
              ~s|{part_id: feature} for each printed part it passes through or sits in, e.g. {"roof_l": "counterbore", "main": "tap"}. Never context: a wood screw into the user's wood needs no hole there, and the fastener check counts the wood as its grip. Defaults to the item's default pair when the parent is in exactly one joint with another part (or the item has one default feature).|
          },
          tolerance: %{
            type: "number",
            description: "mm added to every hole diameter it carves (-0.3 to 0.5, default 0)."
          },
          name: %{
            type: "string",
            description:
              "Label; default the item's title with its length. Say \"exterior\" for outdoor wood screws, \"N up\" for magnets."
          },
          render: %{type: "boolean", description: "Default true: render, check and look."}
        },
        ~w(id item parent)
      ),
      tool(
        "bom",
        "What to buy: every hardware item and length in the scene, counted over its copies, plus glue for glue joints, then the tools. Each line says where to buy it (Bambu Maker's Supply code and packs needed, else a McMaster-Carr part number, else an Amazon search link) and notes where Bambu's differs, such as carbon steel screws in a design that goes outdoors. Text, then the same lines as JSON.",
        %{}
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("hardware_catalog", args, _project), do: text(catalog_text(args["kind"], args["size"]))
  def run("bom", _args, project), do: bom(project)
  def run("add_hardware", args, project), do: add(project, args)

  ## hardware_catalog

  @doc "The catalog as text: items (filtered by kind and size), grouped by kind, then the practice rules."
  @spec catalog_text(String.t() | nil, String.t() | nil) :: String.t()
  def catalog_text(kind \\ nil, size \\ nil) do
    items =
      for item <- Hardware.catalog()["items"],
          kind in [nil, ""] or item["kind"] == kind,
          size in [nil, ""] or same_size?(item["size"], size),
          do: item

    body =
      if items == [] do
        "No catalog items match#{filter_label(kind, size)}."
      else
        items
        |> Enum.group_by(& &1["kind"])
        |> Enum.sort_by(fn {k, _} -> Enum.find_index(@kinds, &(&1 == k)) || 99 end)
        |> Enum.map_join("\n\n", fn {k, group} ->
          "#{heading(k)}:\n" <> Enum.map_join(group, "\n", &item_line/1)
        end)
      end

    practice =
      Hardware.catalog()["practice"]
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {rule, i} -> "#{i}. #{rule}" end)

    body <>
      "\n\nFrames: +Z points out of the hole the way the item came in. Screws: origin under the head (flat heads: the top, flush), tip at z = -length. Nuts: bearing face, body below. Inserts: top face flush with the surface. Washers: face on the part, body above. Magnets: face toward the mating part, body below. Bearings: seat face, body above. Pins: middle. Springs: seated end, body above." <>
      "\n\nPractice:\n" <> practice
  end

  defp same_size?(nil, _), do: false
  defp same_size?(a, b), do: String.downcase(a) == String.downcase(String.trim(b))

  defp filter_label(kind, size),
    do:
      [kind && " kind #{kind}", size && " size #{size}"]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(",")

  defp heading(kind),
    do: kind |> String.replace("_", " ") |> String.capitalize() |> Kernel.<>("s")

  defp item_line(item) do
    lengths =
      case item["lengths"] do
        [_ | _] = ls ->
          " Lengths #{Enum.map_join(ls, ", ", & &1["label"])} (default #{Hardware.length_label(item, item["length_default"])})."

        _ ->
          ""
      end

    params =
      case item["params"] do
        %{} = p when map_size(p) > 0 ->
          " Params: " <>
            Enum.map_join(p, ", ", fn {k, v} ->
              "#{k} #{fmt(v["default"])} (#{v["description"]})"
            end) <> "."

        _ ->
          ""
      end

    features = Enum.map_join(item["features"], "; ", fn {name, f} -> feature_label(name, f) end)

    defaults =
      case item["default_holes"] do
        [] -> "none"
        names -> Enum.join(names, ", ")
      end

    extras =
      [
        item["pull_n"] && "pull about #{fmt(item["pull_n"])} N",
        item["tool"] && "tool: #{item["tool"]["name"]}"
      ]
      |> Enum.reject(&(&1 in [nil, false]))
      |> Enum.map_join("", &" #{String.capitalize(&1)}.")

    "- #{item["id"]}: #{item["title"]} (#{item["standard"]}).#{lengths}#{params} Holes: #{features}. Default: #{defaults}.#{extras}"
  end

  defp feature_label(name, f) do
    size = feature_size(f)
    if String.starts_with?(size, name), do: size, else: "#{name} #{size}"
  end

  defp feature_size(%{"type" => type, "depth" => 0} = f) when type in ~w(pocket captive),
    do: "#{type} #{fmt_d(f["d"])}, flush"

  defp feature_size(%{"type" => type} = f) do
    d = &fmt_d/1

    case type do
      t when t in ~w(counterbore countersink) ->
        "#{t} #{d.(f["head_d"])} / #{d.(f["d"])}"

      "trap" ->
        "hex trap #{fmt(f["s"])} x #{fmt(f["h"])}"

      "slot" ->
        "side slot #{fmt(f["s"])} x #{fmt(f["h"])}"

      "thread" ->
        "thread M#{fmt(f["d"])} x #{fmt(f["pitch"])}" <>
          if(f["min_engage"], do: " (engage #{fmt(f["min_engage"])} mm)", else: "")

      "blind" ->
        "blind #{d.(f["d"])}" <>
          if(f["min_engage"], do: " (engage #{fmt(f["min_engage"])} mm)", else: "")

      t when t in ~w(insert pocket captive) ->
        "#{t} #{d.(f["d"])} x #{d.(f["depth"])} deep"

      t ->
        "#{t} #{d.(f["d"])}"
    end
  end

  defp fmt_d(%{"param" => p, "add" => add}), do: "#{p} + #{fmt(add)}"
  defp fmt_d(v), do: fmt(v)

  defp fmt(n) when is_float(n), do: Hardware.fmt(n)
  defp fmt(n), do: to_string(n)

  ## bom

  defp bom(project) do
    case Hardware.bom(project) do
      {:ok, lines} ->
        text(
          Hardware.bom_text(lines, project.title) <>
            "\n\n" <> Jason.encode!(Enum.map(lines, &Map.delete(&1, "sources")), pretty: true)
        )

      {:error, msg} ->
        error(msg)
    end
  end

  ## add_hardware

  defp add(project, %{"id" => id, "item" => item_id, "parent" => parent} = args) do
    scene = Scene.load(project)

    cond do
      Scene.get(scene, id) ->
        error("#{id} already exists. Change it with update_object, or pick another id.")

      is_nil(Hardware.item(item_id)) ->
        error("No catalog item #{inspect(item_id)}. hardware_catalog lists them.")

      true ->
        with {:ok, holes} <- holes(scene, Hardware.item(item_id), parent, args["holes"]),
             {:ok, obj} <- Scene.put_object(project, attrs(args, holes)) do
          if args["render"] == false,
            do:
              text(
                "Added #{id}: #{Hardware.title(obj.source)} at #{where(obj)}. Not rendered (render: false), so not checked."
              ),
            else: rendered(project, obj)
        else
          {:error, msg} -> error(msg)
        end
    end
  end

  defp add(_project, _args), do: error("add_hardware needs id, item and parent.")

  defp attrs(args, holes) do
    source =
      %{"type" => "hardware", "item" => args["item"]}
      |> put_some("length", args["length"])
      |> put_some("params", args["params"])

    %{
      "id" => args["id"],
      "role" => "hardware",
      "source" => source,
      "parent" => args["parent"],
      "holes" => holes
    }
    |> put_some("anchor", args["anchor"])
    |> put_some("transform", args["transform"])
    |> put_some("tolerance", args["tolerance"])
    |> put_some("name", args["name"])
  end

  defp put_some(map, _k, nil), do: map
  defp put_some(map, k, v), do: Map.put(map, k, v)

  # The item's default pair needs to know the other part: the one the parent is
  # joined to. One default feature goes in the parent alone.
  defp holes(_scene, _item, _parent, %{} = holes), do: {:ok, holes}

  defp holes(scene, item, parent, nil) do
    parent_obj = Scene.get(scene, parent)

    case {parent_obj, item["default_holes"]} do
      {%Object{role: "part"}, [only]} ->
        {:ok, %{parent => only}}

      {%Object{role: "part"}, [first | _] = defaults} ->
        case joined_parts(scene, parent) do
          [other] ->
            {:ok, %{parent => first, other => List.last(defaults)}}

          _ ->
            {:error,
             "holes is required: #{parent} isn't in exactly one joint with another part, so Clay can't tell which part the #{item["id"]} goes into. Say e.g. {\"#{parent}\": \"#{first}\", \"<other part>\": \"#{List.last(defaults)}\"}."}
        end

      {%Object{role: "part"}, []} ->
        {:ok, %{}}

      _ ->
        {:ok, %{}}
    end
  end

  defp joined_parts(scene, part) do
    for j <- scene.joints,
        part in [j["a"], j["b"]],
        other = if(j["a"] == part, do: j["b"], else: j["a"]),
        match?(%Object{role: "part"}, Scene.get(scene, other)),
        uniq: true,
        do: other
  end

  defp rendered(project, %Object{id: id}) do
    case Assembly.render(project, views: false) do
      {:ok, _} ->
        scene = Scene.load(project)
        obj = Scene.get(scene, id)
        count = length(Scene.instance_matrices(scene, id, Scene.cached_anchors(project), 0))
        lines = [headline(obj, count), holes_line(obj), fasteners_line(project, id, count)]
        text = Enum.join(Enum.reject(lines, &is_nil/1), "\n")

        case Assembly.look(project, highlight: [id], views: close_views(id)) do
          {:ok, path} ->
            ok([
              %{type: "text", text: text <> "\nLook: #{Path.relative_to(path, project.dir)}"},
              image(path)
            ])

          {:error, msg} ->
            text(text <> "\n(no image: #{msg})")
        end

      {:error, failed} ->
        error(
          "Added #{id}, but the render failed, so fix this first:\n" <>
            Enum.map_join(failed, "\n", fn {k, v} -> "#{k}: #{v}" end)
        )
    end
  end

  defp close_views(id) do
    [
      %{"title" => "Close up", "azimuth" => -60, "elevation" => 30, "fit" => [id], "zoom" => 0.6},
      %{"title" => "Whole", "azimuth" => -60, "elevation" => 30}
    ]
  end

  defp headline(%Object{} = obj, count) do
    "Added #{obj.id}: #{describe(obj, count)} at #{where(obj)}."
  end

  defp where(%Object{anchor: nil, parent: parent}), do: parent
  defp where(%Object{anchor: anchor, parent: parent}), do: "#{parent}@#{anchor}"

  defp describe(%Object{source: source}, count),
    do: "#{count} × #{Hardware.title(source)}"

  defp holes_line(%Object{holes: holes} = obj) when map_size(holes) > 0 do
    item = Hardware.item(obj.source["item"])
    tol = obj.tolerance || 0

    "Holes: " <>
      Enum.map_join(holes, ", ", fn {part, feature} ->
        "#{part} #{feature_label(feature, widened(item["features"][feature], tol))}"
      end) <> if(tol != 0, do: " (tolerance #{fmt(tol)} mm included)", else: "") <> "."
  end

  defp holes_line(_obj), do: "Holes: none (it sits against a surface or in a modelled pocket)."

  defp widened(%{} = f, tol) when tol != 0 do
    Map.new(f, fn
      {k, v} when k in ~w(d head_d s) and is_number(v) -> {k, v + tol}
      kv -> kv
    end)
  end

  defp widened(f, _tol), do: f

  defp fasteners_line(project, id, count) do
    case Check.check(project, objects: [id]) do
      {:ok, %{"issues" => []}} ->
        "Fasteners: #{count} #{if count == 1, do: "copy", else: "copies"}, no problems."

      {:ok, %{"issues" => issues}} ->
        "Fasteners: #{count} #{if count == 1, do: "copy", else: "copies"};\n" <>
          Check.summary(issues)

      {:error, msg} ->
        "Fasteners: not checked (#{msg})."
    end
  end
end
