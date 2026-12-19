defmodule Clay.Assembly.Look do
  @moduledoc """
  Builds the spec for `clay-py look` (docs/SCENES.md, "Python CLIs") from a
  scene: role colours and ghosting, highlights, hidden objects, a motion time,
  an exploded layout, and views framed on what matters.

  A hardware object with several copies (`screw_*`) is drawn as one mesh
  holding every copy, so the legend names it once.

  Views frame every shown object except `context` ones by default, so a wall
  or a plywood sheet doesn't shrink the part to a speck. Pass `"fit": "all"`
  in a view to frame everything.

  A volume is drawn only when highlighted, and frames nothing by default:
  its part's STL already shows what it does.
  """

  alias Clay.Scene
  alias Clay.Scene.{Math, Object}

  @alpha %{
    "part" => 1.0,
    "fixture" => 0.45,
    "context" => 0.35,
    "reference" => 0.25,
    "hardware" => 1.0,
    "volume" => 0.0
  }
  # A volume is already in its part's surface: it shows only when the agent
  # highlights it, to see what it placed.
  @lit_volume 0.35
  @highlight "#e11d48"

  @presets %{
    "iso" => %{"title" => "Iso", "azimuth" => -60, "elevation" => 30},
    "front" => %{"title" => "Front", "azimuth" => -90, "elevation" => 0, "ortho" => true},
    "back" => %{"title" => "Back", "azimuth" => 90, "elevation" => 0, "ortho" => true},
    "right" => %{"title" => "Right", "azimuth" => 0, "elevation" => 0, "ortho" => true},
    "left" => %{"title" => "Left", "azimuth" => 180, "elevation" => 0, "ortho" => true},
    "top" => %{"title" => "Top", "azimuth" => -90, "elevation" => 90, "ortho" => true},
    "bottom" => %{"title" => "Bottom", "azimuth" => -90, "elevation" => -90, "ortho" => true}
  }

  def presets, do: Map.keys(@presets)

  @doc """
  `{:ok, spec}` or `{:error, reason}`. `rendered` maps object ids to
  `%{stl:, bbox:}` (bbox in the object's own frame); objects without an entry
  are left out and listed in `notes`. Options as in `Clay.Assembly.look/2`.
  """
  def spec(%Scene{} = scene, anchors, rendered, opts) do
    t = opts[:t] || 0
    hide = MapSet.new(List.wrap(opts[:hide]))
    highlight = MapSet.new(List.wrap(opts[:highlight]))
    known = MapSet.new(scene.objects, & &1.id)

    with :ok <- known_ids(MapSet.union(hide, highlight), known),
         {:ok, section} <- section(opts[:section]) do
      shown =
        Enum.filter(
          scene.objects,
          &(&1.visible and &1.id not in hide and Map.has_key?(rendered, &1.id))
        )

      shown =
        Enum.uniq(
          shown ++
            Enum.filter(scene.objects, &(&1.id in highlight and Map.has_key?(rendered, &1.id)))
        )

      # A hidden object a view frames (the tools, to look into their pockets) is
      # kept to frame by, undrawn: alpha 0 leaves it out of the picture and the legend.
      framed = fit_ids(opts[:views])

      unseen =
        for o <- scene.objects,
            o.id in framed,
            o not in shown,
            Map.has_key?(rendered, o.id),
            do: o

      matrices = Map.new(shown ++ unseen, &{&1.id, Scene.world_matrix(scene, &1.id, anchors, t)})
      matrices = explode(matrices, scene, anchors, rendered, opts[:explode] || 0)

      objects =
        for o <- shown ++ unseen do
          lit = o.id in highlight

          %{
            "id" => o.id,
            "label" => o.name,
            "stl" => copies_stl(scene, o, anchors, rendered[o.id].stl, t),
            "matrix" => matrices[o.id],
            # Each object's own colour, as the phone's viewer draws it.
            "color" => if(lit, do: @highlight, else: Object.shown_color(o)),
            "alpha" => alpha(o, lit, o in unseen),
            "highlight" => lit
          }
        end

      # A laser part's engraving and scores, burned dark (docs/LASER.md 3).
      marks =
        for o <- shown,
            Clay.Laser.part?(o),
            marks = Clay.Laser.marks_path(rendered[o.id].stl),
            File.regular?(marks) do
          %{
            "id" => "#{o.id}__marks",
            "label" => o.name,
            "stl" => marks,
            "matrix" => matrices[o.id],
            "color" =>
              (Clay.Laser.material(o.laser["material"]) || %{})["engrave_color"] || "#5b3a1e",
            "alpha" => 1.0,
            "highlight" => o.id in highlight,
            "legend" => false
          }
        end

      objects = objects ++ marks

      focus = for o <- shown, o.role not in ~w(context volume), do: o.id
      focus = if focus == [], do: nil, else: focus

      with {:ok, views} <- views(opts[:views], section, focus) do
        skipped =
          for o <- scene.objects,
              o.visible,
              o.id not in hide,
              not Map.has_key?(rendered, o.id),
              do: o.id

        {:ok,
         %{
           "objects" => objects ++ List.wrap(opts[:extra]),
           "views" => views,
           "section" => section,
           "size" => size(opts[:size]),
           "legend" => Keyword.get(opts, :legend, true),
           "markers" => opts[:markers] || [],
           "notes" =>
             if(skipped == [],
               do: [],
               else: ["Not rendered yet, so not shown: #{Enum.join(skipped, ", ")}."]
             )
         }}
      end
    end
  end

  defp alpha(_o, _lit, true = _unseen), do: 0.0
  defp alpha(%Object{role: "volume"}, true = _lit, _unseen), do: @lit_volume
  defp alpha(o, _lit, _unseen), do: Map.get(@alpha, o.role, 1.0)

  defp copies_stl(scene, %Object{role: "hardware"} = o, anchors, stl, t) do
    case Scene.instance_matrices(scene, o.id, anchors, t) do
      [first, _ | _] = copies ->
        inv = Math.invert(first)

        case Clay.Hardware.Copies.merged(stl, Enum.map(copies, &Math.multiply(inv, &1))) do
          {:ok, merged} -> merged
          {:error, _} -> stl
        end

      _ ->
        stl
    end
  end

  defp copies_stl(_scene, _o, _anchors, stl, _t), do: stl

  defp fit_ids(views) when is_list(views) do
    views
    |> Enum.flat_map(fn
      %{} = v -> List.wrap(v["fit"] || v[:fit])
      _name -> []
    end)
    |> Enum.reject(&(&1 == "all"))
    |> MapSet.new()
  end

  defp fit_ids(_views), do: MapSet.new()

  defp known_ids(ids, known) do
    case Enum.reject(ids, &MapSet.member?(known, &1)) do
      [] ->
        :ok

      unknown ->
        {:error,
         "no objects #{Enum.join(unknown, ", ")} in the scene (objects: #{known |> Enum.sort() |> Enum.join(", ")})"}
    end
  end

  defp section(nil), do: {:ok, nil}

  defp section(%{} = s) do
    s = Map.new(s, fn {k, v} -> {to_string(k), v} end)
    axis = to_string(s["axis"] || "z")
    keep = to_string(s["keep"] || "below")

    cond do
      axis not in ~w(x y z) -> {:error, "section axis must be x, y or z"}
      keep not in ~w(below above) -> {:error, "section keep must be below or above"}
      not is_number(s["offset"] || 0) -> {:error, "section offset must be a number (mm)"}
      true -> {:ok, %{"axis" => axis, "offset" => s["offset"] || 0, "keep" => keep}}
    end
  end

  defp section(_),
    do: {:error, ~s(section must be {"axis": "x"|"y"|"z", "offset": mm, "keep": "below"|"above"})}

  defp views(nil, nil, focus), do: views(~w(iso front right top), nil, focus)
  defp views(nil, section, focus), do: views(section_views(section), section, focus)

  defp views(list, _section, focus) when is_list(list) and list != [] do
    Enum.reduce_while(Enum.with_index(list, 1), {:ok, []}, fn {v, i}, {:ok, acc} ->
      case view(v, i, focus) do
        {:ok, view} -> {:cont, {:ok, acc ++ [view]}}
        error -> {:halt, error}
      end
    end)
  end

  defp views([], section, focus), do: views(nil, section, focus)

  defp views(_, _section, _focus),
    do: {:error, "views must be a list of view names or view objects"}

  defp view(name, i, focus) when is_binary(name), do: view(%{"preset" => name}, i, focus)

  # A map may start from a named view: %{"preset" => "top", "fit" => ["holder"]}.
  defp view(%{} = v, i, focus) do
    v = Map.new(v, fn {k, val} -> {to_string(k), val} end)

    case v["preset"] && @presets[String.downcase(to_string(v["preset"]))] do
      nil when is_map_key(v, "preset") ->
        {:error,
         "unknown view #{inspect(v["preset"])}; named views: #{Enum.join(Enum.sort(presets()), ", ")}"}

      preset ->
        v |> Map.delete("preset") |> then(&Map.merge(preset || %{}, &1)) |> framed(i, focus)
    end
  end

  defp view(other, _i, _focus), do: {:error, "bad view #{inspect(other)}"}

  defp framed(v, i, focus) do
    fit =
      case v["fit"] do
        "all" -> nil
        nil -> focus
        ids -> List.wrap(ids)
      end

    {:ok,
     %{
       "title" => v["title"] || "View #{i}",
       "azimuth" => v["azimuth"] || -60,
       "elevation" => v["elevation"] || 30,
       "fit" => fit,
       "zoom" => v["zoom"] || 1.0,
       "ortho" => v["ortho"] == true
     }
     |> put_given("center", v["center"])
     |> put_given("size", v["size"])}
  end

  defp put_given(map, _key, nil), do: map
  defp put_given(map, key, value), do: Map.put(map, key, value)

  # Looking straight at the cut face, and an iso from the same side.
  defp section_views(%{"axis" => "z", "keep" => keep}) do
    below = keep == "below"

    [
      %{"title" => "Section iso", "azimuth" => -60, "elevation" => if(below, do: 50, else: -40)},
      %{
        "title" => "Cut face",
        "azimuth" => -90,
        "elevation" => if(below, do: 90, else: -90),
        "ortho" => true
      }
    ]
  end

  defp section_views(%{"axis" => axis, "keep" => keep}) do
    az = %{"x" => 0, "y" => 90}[axis] + if(keep == "below", do: 0, else: 180)

    [
      %{
        "title" => "Section iso",
        "azimuth" => az + if(az == 180, do: 30, else: -30),
        "elevation" => 30
      },
      %{"title" => "Cut face", "azimuth" => az, "elevation" => 0, "ortho" => true}
    ]
  end

  defp size(nil), do: [1200, 1200]
  defp size(n) when is_integer(n), do: [n, n]
  defp size([w, h]), do: [w, h]

  @doc """
  Spreads the shown objects apart the way the phone viewer's Explode does
  (assets/js/viewer/objects.js), so a look matches what the user sees. Roots
  move away from the middle of the scene, children away from their parent's
  centre on top of the parent's own offset, and an object with its own removal
  path moves along it instead, so a fixture comes out of its pocket. Hardware
  backs out of its holes along its own +Z, by its length plus 10 mm. A fixed
  push, a fifth of the scene's size, separates objects whose centres coincide.
  """
  def explode(matrices, _scene, _anchors, _rendered, factor) when factor == 0, do: matrices

  def explode(matrices, scene, anchors, rendered, factor) do
    boxes =
      for {id, m} <- matrices,
          bbox = rendered[id][:bbox],
          into: %{},
          do: {id, world_bbox(bbox, m)}

    case Map.values(boxes) do
      [] ->
        matrices

      all ->
        {lo, hi} =
          Enum.reduce(all, fn {l, h}, {al, ah} ->
            {Enum.zip_with(l, al, &min/2), Enum.zip_with(h, ah, &max/2)}
          end)

        ctx = %{
          scene: scene,
          anchors: anchors,
          factor: factor,
          centres: Map.new(boxes, fn {id, {l, h}} -> {id, mid(l, h)} end),
          centre: mid(lo, hi),
          push: norm(sub(hi, lo)) * 0.2
        }

        Map.new(matrices, fn {id, m} ->
          case offset(ctx, id) do
            nil -> {id, m}
            offset -> {id, Math.multiply(Math.from_transform(%{"translate" => offset}), m)}
          end
        end)
    end
  end

  defp offset(ctx, id) do
    case Scene.get(ctx.scene, id) do
      %Object{role: "hardware"} = o -> hardware_offset(ctx, o)
      _ -> body_offset(ctx, id)
    end
  end

  defp hardware_offset(ctx, %Object{} = o) do
    [_, _, zx, _, _, _, zy, _, _, _, zz | _] =
      Scene.world_matrix(ctx.scene, o.id, ctx.anchors, 0)

    reach = (Clay.Hardware.length_mm(o.source) || 0) + 10
    own = scale([zx, zy, zz], ctx.factor * reach)
    parent = (o.parent && offset(ctx, o.parent)) || [0.0, 0.0, 0.0]
    add(own, parent)
  end

  defp body_offset(ctx, id) do
    with c when c != nil <- ctx.centres[id],
         %Object{parent: parent} <- Scene.get(ctx.scene, id) do
      from = parent && ctx.centres[parent]
      # Children of a moving parent carry its motion too; only the mover uses its path.
      own_path? = Scene.moving?(ctx.scene, id) and !(parent && Scene.moving?(ctx.scene, parent))
      path = if own_path?, do: travel(ctx, id)
      d = if path && dot(path, path) > 1.0e-6, do: path, else: sub(c, from || ctx.centre)

      cond do
        dot(d, d) < 1.0e-8 and is_nil(from) ->
          nil

        true ->
          d = if dot(d, d) < 1.0e-8, do: [0.0, 0.0, 1.0e-4], else: d
          unit = scale(d, 1 / norm(d))
          own = add(scale(d, ctx.factor), scale(unit, ctx.factor * ctx.push))
          if from, do: add(own, offset(ctx, parent) || [0.0, 0.0, 0.0]), else: own
      end
    else
      _ -> nil
    end
  end

  # Where the motion takes the object, from seated (t = 0) to fully out (t = 1).
  defp travel(ctx, id) do
    at = fn t ->
      Math.transform_point(Scene.world_matrix(ctx.scene, id, ctx.anchors, t), [0, 0, 0])
    end

    sub(at.(1.0), at.(0.0))
  end

  defp mid(a, b), do: Enum.zip_with(a, b, &((&1 + &2) / 2))
  defp add(a, b), do: Enum.zip_with(a, b, &+/2)
  defp sub(a, b), do: Enum.zip_with(a, b, &-/2)
  defp scale(a, k), do: Enum.map(a, &(&1 * k))
  defp dot(a, b), do: a |> Enum.zip_with(b, &*/2) |> Enum.sum()
  defp norm(a), do: :math.sqrt(dot(a, a))

  defp world_bbox(%{min: [x0, y0, z0], max: [x1, y1, z1]}, m) do
    points =
      for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1], do: Math.transform_point(m, [x, y, z])

    {points |> Enum.zip_with(& &1) |> Enum.map(&Enum.min/1),
     points |> Enum.zip_with(& &1) |> Enum.map(&Enum.max/1)}
  end
end
