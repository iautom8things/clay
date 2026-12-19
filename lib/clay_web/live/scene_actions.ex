defmodule ClayWeb.SceneActions do
  @moduledoc """
  Turns what the user does in the Objects tab into scene changes: inspector
  edits, motion presets, new objects from the add sheet, and viewer snapshots.

  Changes are string-keyed maps for `Clay.Scene.update_object/3`, which merges
  `transform` and `source` shallowly and replaces everything else.
  """

  alias Clay.{Assembly, Cli, History, Project, Scene, Templates}
  alias Clay.Scene.{Math, Object, Volume}

  @axes ~w(x y z)
  # World directions as {axis, sign}: straight up, and out towards the front (-Y).
  @presets %{"lift" => {2, 1}, "slide" => {1, -1}}

  def axes, do: @axes

  ## World axes

  # The panel shows positions and motion steps along the world axes, as the
  # viewer's Move arrows and the axis colours do, while scene.json keeps them in
  # the frame they live in. `frames` holds those frames' rotations (4 x 4,
  # row-major, no translation): `frame` is where the transform lives (the
  # parent's world pose at t = 0, then the anchor) and `world` is the object's
  # own rotation, which its motion path is written in.
  @world %{frame: Math.identity(), world: Math.identity()}

  @doc "The rotations behind the panel's world-axis numbers for object `id` (identity when it can't be placed)."
  def frames(%Scene{} = scene, id, anchors) do
    case Scene.get(scene, id || "") do
      nil ->
        @world

      o ->
        %{
          frame: frame_rotation(scene, o, anchors),
          world: scene |> Scene.world_matrix(id, anchors) |> rotation() |> snap()
        }
    end
  rescue
    ArgumentError -> @world
  end

  def frames(_scene, _id, _anchors), do: @world

  defp frame_rotation(_scene, %Object{parent: nil}, _anchors), do: Math.identity()

  defp frame_rotation(scene, %Object{parent: parent, anchor: anchor}, anchors) do
    parent_world = Scene.world_matrix(scene, parent, anchors)

    case anchors |> Map.get(parent, %{}) |> Map.get(anchor) do
      [_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _] = a ->
        Math.multiply(parent_world, Enum.map(a, &(&1 * 1.0)))

      _ ->
        parent_world
    end
    |> rotation()
    |> snap()
  end

  @doc "Whether a frame from `frames/3` is turned at all."
  def turned?(rotation), do: rotation != Math.identity()

  @doc "The object's offset from where it's pinned, along the world axes."
  def position(%Object{} = o, frames \\ @world),
    do: to_world(frames.frame, o.transform["translate"])

  @doc "A motion step's move along the world axes."
  def step_move(kf, frames \\ @world), do: to_world(frames.world, kf["translate"])

  # Unturned frames pass numbers through untouched, so what the user typed is what they see.
  defp to_world(r, v) do
    v = vec3(v)

    if turned?(r),
      do: r |> Math.transform_point(v) |> Enum.map(&tidy(Float.round(&1, 2))),
      else: v
  end

  defp to_local(r, v) do
    if turned?(r),
      do: r |> transpose() |> Math.transform_point(v) |> Enum.map(&tidy(&1 * 1.0)),
      else: v
  end

  defp rotation(m),
    do: m |> List.replace_at(3, 0.0) |> List.replace_at(7, 0.0) |> List.replace_at(11, 0.0)

  defp transpose([a, b, c, _, d, e, f, _, g, h, i, _ | _]),
    do: [a, d, g, 0.0, b, e, h, 0.0, c, f, i, 0.0, 0.0, 0.0, 0.0, 1.0]

  defp snap(m), do: if(Math.close?(m, Math.identity()), do: Math.identity(), else: m)

  ## Panel edits

  @doc """
  The change for the one input the user touched (the form's `_target`), or
  `nil` while that input doesn't hold a usable value yet, e.g. a half-typed
  number. Positions and motion moves arrive along the world axes and are
  stored in their own frames (see `frames/3`). Reparenting is handled by the
  caller, which keeps the world pose.
  """
  def change(o, params, frames \\ @world)

  def change(%Object{} = o, %{"_target" => target} = params, frames),
    do: field(o, target, params, frames)

  def change(_o, _params, _frames), do: nil

  defp field(o, [<<?t, axis::binary>>], params, frames) when axis in @axes do
    with {:ok, v} <- num(params["t" <> axis]) do
      %{
        "transform" => %{
          "translate" => to_local(frames.frame, put_axis(position(o, frames), axis, v))
        }
      }
    else
      _ -> nil
    end
  end

  defp field(o, ["m", index, <<?t, axis::binary>>], params, frames) when axis in @axes do
    path = keyframes(o)

    with {i, ""} <- Integer.parse(index),
         %{} = kf <- Enum.at(path, i),
         {:ok, v} <- num(get_in(params, ["m", index, "t" <> axis])) do
      move = to_local(frames.world, put_axis(step_move(kf, frames), axis, v))

      %{
        "motion" => %{
          "path" => List.replace_at(path, i, tidy_keyframe(Map.put(kf, "translate", move)))
        }
      }
    else
      _ -> nil
    end
  end

  defp field(o, target, params, _frames), do: field(o, target, params)

  defp field(_o, ["name"], %{"name" => name}) do
    case String.trim(name) do
      "" -> nil
      name -> %{"name" => name}
    end
  end

  defp field(_o, ["role"], %{"role" => role}),
    do: if(role in Object.pickable_roles(), do: %{"role" => role})

  defp field(_o, ["anchor"], %{"anchor" => anchor}), do: %{"anchor" => blank_nil(anchor)}

  defp field(_o, ["color"], %{"color" => color}),
    do: if(color =~ ~r/^#[0-9a-fA-F]{6}$/, do: %{"color" => String.downcase(color)})

  defp field(_o, ["clearance"], %{"clearance" => raw}) do
    with {:ok, v} when v >= 0 <- num(raw), do: %{"clearance" => v}, else: (_ -> nil)
  end

  defp field(o, [<<?r, axis::binary>>], params) when axis in @axes do
    with {:ok, v} <- num(params["r" <> axis]) do
      # The inspector's stepper runs past 180; the scene keeps (-180, 180].
      %{"transform" => %{"rotate" => put_axis(o.transform["rotate"], axis, wrap_degrees(v))}}
    else
      _ -> nil
    end
  end

  defp field(o, ["m", index, <<?r, axis::binary>>], params) when axis in @axes do
    path = keyframes(o)

    with {i, ""} <- Integer.parse(index),
         %{} = kf <- Enum.at(path, i),
         {:ok, v} <- num(get_in(params, ["m", index, "r" <> axis])) do
      kf = kf |> Map.put("rotate", put_axis(kf["rotate"], axis, v)) |> tidy_keyframe()
      %{"motion" => %{"path" => List.replace_at(path, i, kf)}}
    else
      _ -> nil
    end
  end

  defp field(%Object{role: "volume"} = o, ["volume", "effect"], params) do
    case get_in(params, ["volume", "effect"]) do
      kind when kind in ~w(carve add supports no_supports) ->
        if kind in Volume.kinds(), do: %{"volume" => %{"kind" => kind}}

      preset when preset in ~w(stronger solid lighter) ->
        if "settings" in Volume.kinds(),
          do: %{"volume" => %{"kind" => "settings", "settings" => Volume.preset_settings(preset)}}

      "settings" ->
        if "settings" in Volume.kinds() do
          if o.volume["kind"] == "settings",
            do: nil,
            else: %{
              "volume" => %{
                "kind" => "settings",
                "settings" => Volume.preset_settings("stronger")
              }
            }
        end

      "custom" ->
        if "settings" in Volume.kinds() and o.volume["kind"] != "settings",
          do: %{
            "volume" => %{"kind" => "settings", "settings" => Volume.preset_settings("stronger")}
          }

      _ ->
        nil
    end
  end

  defp field(
         %Object{role: "volume", volume: %{"kind" => "settings"} = v},
         ["volume", "settings", key],
         params
       ) do
    case Volume.settings_keys()[key] do
      nil ->
        nil

      rule ->
        raw = get_in(params, ["volume", "settings", key])
        current = v["settings"] || %{}
        parse_volume_setting(rule, key, raw, current)
    end
  end

  defp field(%Object{role: "volume"}, ["volume", "fit"], params) do
    case get_in(params, ["volume", "fit"]) do
      "" -> %{"volume" => %{"fit" => nil}}
      fit -> if fit in Volume.fits(), do: %{"volume" => %{"fit" => fit}}
    end
  end

  defp field(%Object{source: %{"type" => "primitive"}} = o, ["src", "shape"], params) do
    case get_in(params, ["src", "shape"]) do
      shape when shape in ~w(box cylinder sphere) ->
        convert_primitive_shape(o, shape)

      _ ->
        nil
    end
  end

  defp field(o, ["src", key], params) do
    with {:ok, v} <- num(get_in(params, ["src", key])) do
      source_change(o.source, key, v)
    else
      _ -> nil
    end
  end

  defp field(_o, _target, _params), do: nil

  defp parse_volume_setting(rule, key, raw, current) do
    trimmed = raw |> to_string() |> String.trim()

    cond do
      trimmed == "" ->
        # Never clear the last remaining setting key on a settings volume.
        if Map.has_key?(current, key) and map_size(current) > 1,
          do: %{"volume" => %{"settings" => %{key => nil}}}

      match?({:int, _, _}, rule) ->
        {:int, lo, hi} = rule

        with {:ok, v} <- num(trimmed),
             n = round(v),
             true <- abs(v - n) < 1.0e-6 and n >= lo and n <= hi do
          %{"volume" => %{"settings" => %{key => n}}}
        else
          _ -> nil
        end

      match?({:percent, _, _}, rule) ->
        {:percent, lo, hi} = rule

        with {:ok, v} <- num(String.trim_trailing(trimmed, "%")),
             true <- v >= lo and v <= hi do
          %{"volume" => %{"settings" => %{key => tidy(v)}}}
        else
          _ -> nil
        end

      match?({:enum, _}, rule) ->
        {:enum, vals} = rule
        if trimmed in vals, do: %{"volume" => %{"settings" => %{key => trimmed}}}
    end
  end

  defp convert_primitive_shape(%Object{source: %{"shape" => same}}, same), do: nil

  defp convert_primitive_shape(%Object{source: old, transform: transform}, new_shape) do
    old_shape = old["shape"]

    {new_source, shift_z} =
      case {old_shape, new_shape} do
        {"box", "cylinder"} ->
          [x, y, z] = old["size"]
          d = tidy(Float.round((x + y) / 2.0, 1))
          {%{"type" => "primitive", "shape" => "cylinder", "d" => d, "h" => z}, 0.0}

        {"box", "sphere"} ->
          [x, y, z] = old["size"]
          d = tidy(Float.round((x + y + z) / 3.0, 1))
          {%{"type" => "primitive", "shape" => "sphere", "d" => d}, z / 2.0}

        {"cylinder", "box"} ->
          d = old["d"]
          h = old["h"]
          {%{"type" => "primitive", "shape" => "box", "size" => [d, d, h]}, 0.0}

        {"cylinder", "sphere"} ->
          d = old["d"]
          h = old["h"]
          {%{"type" => "primitive", "shape" => "sphere", "d" => d}, h / 2.0}

        {"sphere", "box"} ->
          d = old["d"]
          {%{"type" => "primitive", "shape" => "box", "size" => [d, d, d]}, -d / 2.0}

        {"sphere", "cylinder"} ->
          d = old["d"]
          {%{"type" => "primitive", "shape" => "cylinder", "d" => d, "h" => d}, -d / 2.0}

        _ ->
          {old, 0.0}
      end

    change = %{"source" => new_source}

    if abs(shift_z) > 1.0e-6 do
      # Shift along the object's own local +Z axis (third column of its rotation matrix)
      # so converting between base-seated (box/cylinder) and centred (sphere) keeps its place.
      [_, _, r02, _, _, _, r12, _, _, _, r22 | _] =
        Math.from_transform(%{"rotate" => vec3(transform["rotate"])})

      [tx, ty, tz] = vec3(transform["translate"])

      next =
        Enum.map(
          [tx + r02 * shift_z, ty + r12 * shift_z, tz + r22 * shift_z],
          &tidy(Float.round(&1 * 1.0, 2))
        )

      Map.put(change, "transform", %{"translate" => next})
    else
      change
    end
  end

  @doc """
  Turns a viewer scale/morph drag (`viewer:resized`) into a scene object change
  or a map of SCAD parameter updates.
  """
  def resize_change(%Object{source: %{"type" => "primitive", "shape" => "box"}} = o, params) do
    case params["size"] do
      [x, y, z] when is_number(x) and is_number(y) and is_number(z) ->
        size = Enum.map([x, y, z], &clamp_dim/1)
        change = %{"source" => %{"size" => size}}
        {:object, maybe_put_translate(change, o, params["translate"])}

      _ ->
        :unsupported
    end
  end

  def resize_change(%Object{source: %{"type" => "primitive", "shape" => "cylinder"}} = o, params) do
    case {params["d"], params["h"]} do
      {d, h} when is_number(d) and is_number(h) ->
        change = %{"source" => %{"d" => clamp_dim(d), "h" => clamp_dim(h)}}
        {:object, maybe_put_translate(change, o, params["translate"])}

      _ ->
        :unsupported
    end
  end

  def resize_change(%Object{source: %{"type" => "primitive", "shape" => "sphere"}} = o, params) do
    case params["d"] do
      d when is_number(d) ->
        change = %{"source" => %{"d" => clamp_dim(d)}}
        {:object, maybe_put_translate(change, o, params["translate"])}

      _ ->
        :unsupported
    end
  end

  def resize_change(%Object{source: %{"type" => "outline"}} = o, params) do
    case params["size"] do
      [_, _, z] when is_number(z) ->
        change = %{"source" => %{"thickness" => clamp_dim(z)}}
        {:object, maybe_put_translate(change, o, params["translate"])}

      _ ->
        :unsupported
    end
  end

  def resize_change(_o, _params), do: :unsupported

  defp clamp_dim(v), do: tidy(Float.round(max(v * 1.0, 0.5), 1))

  defp maybe_put_translate(change, _o, [x, y, z])
       when is_number(x) and is_number(y) and is_number(z) do
    t = Enum.map([x, y, z], &tidy(Float.round(&1 * 1.0, 2)))
    Map.put(change, "transform", %{"translate" => t})
  end

  defp maybe_put_translate(change, _o, _), do: change

  ## Direct CAD quick actions (Drop to Bed, Center on Bed, Flatten Bottom)

  @doc """
  An object's own-frame bounding box `%{min: [x,y,z], max: [x,y,z]}`, from the
  last render's manifest `bbox` or derived directly for primitive sources.
  """
  def local_bbox(_object, %{"min" => [x0, y0, z0], "max" => [x1, y1, z1]})
      when is_number(x0) and is_number(y0) and is_number(z0) and is_number(x1) and
             is_number(y1) and is_number(z1) do
    %{min: [x0 * 1.0, y0 * 1.0, z0 * 1.0], max: [x1 * 1.0, y1 * 1.0, z1 * 1.0]}
  end

  def local_bbox(
        %Object{source: %{"type" => "primitive", "shape" => "box", "size" => [w, d, h]}},
        _
      )
      when is_number(w) and is_number(d) and is_number(h) do
    %{min: [-w / 2.0, -d / 2.0, 0.0], max: [w / 2.0, d / 2.0, h * 1.0]}
  end

  def local_bbox(
        %Object{source: %{"type" => "primitive", "shape" => "cylinder", "d" => d, "h" => h}},
        _
      )
      when is_number(d) and is_number(h) do
    r = d / 2.0
    %{min: [-r, -r, 0.0], max: [r, r, h * 1.0]}
  end

  def local_bbox(%Object{source: %{"type" => "primitive", "shape" => "sphere", "d" => d}}, _)
      when is_number(d) do
    r = d / 2.0
    %{min: [-r, -r, -r], max: [r, r, r]}
  end

  def local_bbox(_object, _bbox), do: nil

  @doc """
  The object's axis-aligned world bounding box (all 8 local corners transformed
  by its world matrix at t = 0), or `nil` if no local bbox is known.
  """
  def world_bbox(%Scene{} = scene, id, anchors, bbox) do
    with %Object{} = o <- Scene.get(scene, id),
         %{min: [x0, y0, z0], max: [x1, y1, z1]} <- local_bbox(o, bbox) do
      world = Scene.world_matrix(scene, id, anchors)

      corners =
        for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1] do
          Math.transform_point(world, [x, y, z])
        end

      xs = Enum.map(corners, &Enum.at(&1, 0))
      ys = Enum.map(corners, &Enum.at(&1, 1))
      zs = Enum.map(corners, &Enum.at(&1, 2))
      {min_x, max_x} = {Enum.min(xs), Enum.max(xs)}
      {min_y, max_y} = {Enum.min(ys), Enum.max(ys)}
      {min_z, max_z} = {Enum.min(zs), Enum.max(zs)}

      %{
        min: [min_x, min_y, min_z],
        max: [max_x, max_y, max_z],
        center: [(min_x + max_x) / 2.0, (min_y + max_y) / 2.0, (min_z + max_z) / 2.0],
        size: [max_x - min_x, max_y - min_y, max_z - min_z]
      }
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Transform change that seats `id`'s lowest world point flush on `Z = 0`.
  Returns `{:ok, %{"transform" => local}}`, `:noop` when already on Z = 0, or `nil`.
  """
  def drop_to_bed(%Scene{} = scene, id, anchors, bbox) do
    with %{min: [_, _, min_z]} <- world_bbox(scene, id, anchors, bbox) do
      if abs(min_z) <= 0.005 do
        :noop
      else
        shift_world(scene, id, anchors, [0.0, 0.0, -min_z])
      end
    end
  end

  @doc """
  Transform change that centers `id` at `X = 0, Y = 0` while seating its lowest
  world point flush on `Z = 0`.
  """
  def center_on_bed(%Scene{} = scene, id, anchors, bbox) do
    with %{min: [_, _, min_z], center: [cx, cy, _]} <- world_bbox(scene, id, anchors, bbox) do
      if abs(cx) <= 0.005 and abs(cy) <= 0.005 and abs(min_z) <= 0.005 do
        :noop
      else
        shift_world(scene, id, anchors, [-cx, -cy, -min_z])
      end
    end
  end

  @doc "Whether `object` is a mesh-backed object that Flatten bottom can trim."
  def can_flatten_bottom?(%Object{role: role, source: %{"type" => "mesh"}} = o)
      when role in ~w(part fixture context reference) do
    not Clay.Laser.part?(o)
  end

  def can_flatten_bottom?(_), do: false

  defp shift_world(scene, id, anchors, [dx, dy, dz]) do
    world = Scene.world_matrix(scene, id, anchors)
    translate = Math.from_transform(%{"translate" => [dx, dy, dz]})
    moved = Math.multiply(translate, world)
    local = Scene.local_from_world(scene, id, moved, anchors)

    local =
      Map.new(local, fn {k, v} ->
        {k, Enum.map(v, &tidy(Float.round(&1 * 1.0, 2)))}
      end)

    {:ok, %{"transform" => local}}
  end

  defp source_change(%{"type" => "library"} = s, key, v),
    do: %{"source" => %{"params" => Map.put(s["params"] || %{}, key, v)}}

  defp source_change(%{"type" => "primitive", "shape" => "box"} = s, key, v)
       when key in @axes and v > 0,
       do: %{"source" => %{"size" => put_axis(s["size"], key, v)}}

  defp source_change(%{"type" => "primitive"}, key, v) when key in ~w(d h) and v > 0,
    do: %{"source" => %{key => v}}

  defp source_change(%{"type" => "outline"}, "thickness", v) when v > 0,
    do: %{"source" => %{"thickness" => v}}

  defp source_change(_source, _key, _v), do: nil

  @doc """
  A removal path straight up (`"lift"`) or out the front (`"slide"`), long
  enough to clear the object's own extent plus 10 mm, as the agent's presets
  are. `world` is the object's row-major world matrix at t = 0 and `size` its
  rendered size (nil before the first render); the path is in its own frame.
  """
  def motion_preset("clear", _world, _size), do: %{"motion" => nil}

  def motion_preset(preset, world, size) do
    with {axis, sign} <- @presets[preset] do
      row = world |> Enum.chunk_every(4) |> Enum.at(axis) |> Enum.take(3)

      # A box's extent along a world axis is the sum of |R[axis][i]| * size[i].
      extent =
        case size do
          [_, _, _] -> row |> Enum.zip_with(size, &(abs(&1) * &2)) |> Enum.sum()
          _ -> 50
        end

      # The direction in the object's frame is R^T * e_axis, which is row `axis` of R.
      d = sign * (extent + 10)

      %{
        "motion" => %{
          "path" => [%{"translate" => Enum.map(row, &tidy(Float.round(&1 * d * 1.0, 1)))}]
        }
      }
    end
  end

  @doc "Adds a step that starts where the last one ends, so it can be edited from there."
  def add_step(%Object{} = o) do
    path = keyframes(o)
    step = List.last(path) || %{"translate" => [0, 0, 0]}
    %{"motion" => %{"path" => path ++ [step]}}
  end

  def remove_step(%Object{} = o, index) do
    case List.delete_at(keyframes(o), index) do
      [] -> %{"motion" => nil}
      path -> %{"motion" => %{"path" => path}}
    end
  end

  def keyframes(%Object{motion: %{"path" => path}}) when is_list(path), do: path
  def keyframes(_o), do: []

  defp tidy_keyframe(kf) do
    if vec3(kf["rotate"]) == [0, 0, 0], do: Map.delete(kf, "rotate"), else: kf
  end

  ## New objects

  @doc "A fresh `[a-z0-9_]+` id from a name, unique among `objects` and not taken by `taken?`."
  def unique_id(objects, name, taken? \\ fn _ -> false end) do
    base =
      name
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")
      |> then(&if(&1 == "", do: "object", else: String.slice(&1, 0, 40)))

    ids = MapSet.new(objects, & &1.id)

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}_#{&1}"))
    |> Enum.find(&(not MapSet.member?(ids, &1) and not taken?.(&1)))
  end

  @doc """
  Library models, from `priv/library/index.json`. `"params"` is a list of
  `{name, spec}` in file order, which puts the main dimensions first.
  """
  def library do
    case :persistent_term.get({__MODULE__, :library}, :miss) do
      :miss ->
        entries = load_library()
        if entries != [], do: :persistent_term.put({__MODULE__, :library}, entries)
        entries

      entries ->
        entries
    end
  end

  defp load_library do
    with {:ok, body} <- File.read(Application.app_dir(:clay, "priv/library/index.json")),
         {:ok, entries} when is_list(entries) <- Jason.decode(body, objects: :ordered_objects) do
      for %Jason.OrderedObject{} = e <- entries, entry = plain(e), is_binary(entry["name"]) do
        params =
          with %Jason.OrderedObject{values: values} <- e["params"], do: values, else: (_ -> [])

        Map.put(entry, "params", for({key, spec} <- params, do: {key, plain(spec)}))
      end
    else
      _ -> []
    end
  end

  defp plain(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {k, v} -> {k, plain(v)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(v), do: v

  def library_object(objects, entry, form) do
    name = present(form["name"]) || entry["title"] || entry["name"]

    params =
      for {key, spec} <- entry["params"] || [], into: %{} do
        default = if is_map(spec), do: spec["default"], else: spec

        case num(get_in(form, ["p", key]) || "") do
          {:ok, v} -> {key, v}
          :error -> {key, default}
        end
      end

    %{
      "id" => unique_id(objects, name),
      "name" => name,
      "role" => role(form["role"], entry["role"] || "fixture"),
      "source" => %{"type" => "library", "name" => entry["name"], "params" => params},
      "parent" => blank_nil(form["parent"])
    }
  end

  def primitive_object(objects, form) do
    source =
      case form["shape"] do
        "cylinder" ->
          %{
            "type" => "primitive",
            "shape" => "cylinder",
            "d" => dim(form["d"], 30),
            "h" => dim(form["h"], 60)
          }

        "sphere" ->
          %{"type" => "primitive", "shape" => "sphere", "d" => dim(form["d"], 40)}

        _ ->
          %{
            "type" => "primitive",
            "shape" => "box",
            "size" => Enum.map(@axes, &dim(form[&1], 40))
          }
      end

    name = present(form["name"]) || String.capitalize(source["shape"])

    %{
      "id" => unique_id(objects, name),
      "name" => name,
      "role" => role(form["role"], "part"),
      "source" => source,
      "parent" => blank_nil(form["parent"])
    }
  end

  @doc """
  One-click Bambu-style standalone primitive part, placed on the print bed
  (z = 0, or z = d/2 for a sphere) at a free spot beside existing objects.
  """
  def quick_primitive_attrs(objects, bboxes, shape, role_override \\ "part") do
    {source, half_x, z_base} =
      case shape do
        "cylinder" ->
          {%{"type" => "primitive", "shape" => "cylinder", "d" => 30, "h" => 40}, 15.0, 0}

        "sphere" ->
          {%{"type" => "primitive", "shape" => "sphere", "d" => 30}, 15.0, 15}

        _ ->
          {%{"type" => "primitive", "shape" => "box", "size" => [40, 40, 40]}, 20.0, 0}
      end

    max_x =
      objects
      |> Enum.reject(&(&1.role in ~w(volume source reference)))
      |> Enum.reduce(nil, fn o, acc ->
        tx = o.transform["translate"] |> vec3() |> Enum.at(0)

        right =
          case bboxes[o.id] do
            %{"max" => [mx, _, _]} when is_number(mx) -> tx + mx
            _ -> tx + 20.0
          end

        if is_nil(acc), do: right, else: max(acc, right)
      end)

    x = if is_nil(max_x), do: 0, else: tidy(Float.round(max_x + half_x + 10.0, 1))
    name = String.capitalize(source["shape"])

    %{
      "id" => unique_id(objects, name),
      "name" => name,
      "role" => role(role_override, "part"),
      "source" => source,
      "parent" => nil,
      "transform" => %{"translate" => [x, 0, z_base], "rotate" => [0, 0, 0]}
    }
  end

  @doc """
  Writes `<id>.scad` from a template that includes the generated library and
  shows how to carve a fixture's negative space and adds the object.
  """
  def new_part(%Project{} = project, _objects, form) do
    History.hold(project, "user", fn _save ->
      objects = Scene.load(project).objects
      name = present(form["name"]) || "New part"
      id = unique_id(objects, name, &File.exists?(Path.join(project.dir, "#{&1}.scad")))
      file = "#{id}.scad"
      path = Path.join(project.dir, file)
      fixtures = for o <- objects, o.role == "fixture", do: o.id
      File.write!(path, part_template(name, fixtures))

      attrs = %{
        "id" => id,
        "name" => name,
        "role" => "part",
        "source" => %{"type" => "scad", "file" => file},
        "parent" => blank_nil(form["parent"])
      }

      case Scene.add_objects(project, [attrs]) do
        {:ok, [object]} ->
          {:ok, object}

        {:error, _} = error ->
          File.rm(path)
          error
      end
    end)
  end

  defp part_template(name, fixtures) do
    example = List.first(fixtures, "tape")

    listed =
      if fixtures == [], do: "none yet; add one from Objects", else: Enum.join(fixtures, ", ")

    """
    // #{name}
    // All dimensions in mm, Z up, the print bed is z = 0.
    // Parameters in the first section show up as sliders in Clay.
    include <.clay/clay.scad>

    /* [Size] */
    width = 60; // [5:0.5:300]
    depth = 40; // [5:0.5:300]
    height = 30; // [2:0.5:200]

    /* [Hidden] */
    $fn = 64;

    // Negative space: clay_negative("id") is a held object grown by its
    // clearance and swept along its removal path, in this part's frame.
    //
    //   difference() {
    //     body();
    //     clay_negative("#{example}");
    //   }
    //
    // Fixtures in this scene: #{listed}.
    // %clay_fixture("#{example}"); shows the object itself as a ghost.

    module body() {
      translate([-width / 2, -depth / 2, 0]) cube([width, depth, height]);
    }

    body();

    // Named frames other objects can be pinned to.
    clay_anchor("top", [0, 0, height]);
    """
  end

  @doc """
  Makes part `id` from `template` with `Clay.Templates.create/4`, which renders
  it, then settles it in. Loose fixtures it holds (roots) move to its
  `"pocket"` anchor with their transforms, so a traced layout stays as it lay
  on the mat. `hang` (`{object id, anchor}`, or nil) pins the part there, mated
  by its own anchor of that name when it publishes one: a cleat part's seat
  onto the rail's seat, which holds as its sliders change. Renders again when
  anything moved. `update` reports progress to its job.
  """
  def from_template(%Project{} = project, template, id, attrs, hang, update) do
    update.(stage: "making it from the template and rendering")

    holds = attrs["holds"] || []

    with {:ok, part} <- Templates.create(project, template, id, attrs),
         own = Map.get(Scene.cached_anchors(project), id, %{}),
         placed = hold_changes(project, id, holds, own) ++ hang_change(id, hang, own),
         :ok <- apply_changes(project, placed),
         lifts = lift_changes(project, template, holds),
         :ok <- apply_changes(project, lifts) do
      if placed != [] or lifts != [] do
        update.(stage: "placing it and rendering again")
        Assembly.render(project, views: false)
      end

      {:ok, part}
    end
  end

  # A template whose held tools come out straight up (a cleat holder's block) gives
  # the ones without a removal path that one, so their pockets open to the top
  # instead of sealing them in.
  defp lift_changes(project, template, holds) do
    if Enum.find(Templates.list(), &(&1["name"] == template))["hold_motion"] == "lift" do
      scene = Scene.load(project)
      anchors = Scene.cached_anchors(project)

      sizes =
        for %{"id" => id, "bbox" => %{"size" => size}} <-
              (Assembly.manifest(project) || %{})["objects"] || [],
            into: %{},
            do: {id, size}

      for h <- holds, %Object{motion: nil} <- [Scene.get(scene, h)] do
        {h, motion_preset("lift", Scene.world_matrix(scene, h, anchors), sizes[h])}
      end
    else
      []
    end
  end

  defp hold_changes(project, id, holds, own) do
    scene = Scene.load(project)

    if own["pocket"],
      do:
        for(
          h <- holds,
          %Object{parent: nil} <- [Scene.get(scene, h)],
          do: {h, %{"parent" => id, "anchor" => "pocket"}}
        ),
      else: []
  end

  defp hang_change(_id, nil, _own), do: []

  defp hang_change(id, {parent, anchor}, own) do
    at = if Map.has_key?(own, anchor), do: anchor

    [
      {id,
       %{
         "parent" => parent,
         "anchor" => anchor,
         "at" => at,
         "transform" => %{"translate" => [0, 0, 0], "rotate" => [0, 0, 0]}
       }}
    ]
  end

  defp apply_changes(project, changes) do
    Enum.reduce_while(changes, :ok, fn {id, change}, :ok ->
      case Scene.update_object(project, id, change) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  ## Traced outlines

  @doc """
  The trace card's picks: named "Tool 1"... after their ids, 10 mm thick, and
  on unless `in_scene` (see `traced_in_scene/2`) has them already.
  """
  def default_picks(objects, in_scene \\ %{}) do
    Map.new(objects, fn o ->
      {o["id"],
       %{
         "on" => not Map.has_key?(in_scene, o["id"]),
         "name" => "Tool " <> String.trim_leading(to_string(o["id"]), "t"),
         "thickness" => 10
       }}
    end)
  end

  @doc """
  The traced objects whose outline is in the scene already, as trace id =>
  the name of the scene object that has it. `Clay.Tracing.add_objects/4`
  copies an outline's points to the micron, so this finds the tools added from
  the phone or by the agent, after a reload too, until they're deleted.
  """
  def traced_in_scene(traced, objects) do
    outlines =
      for %Object{source: %{"type" => "outline", "points" => points}, name: name} <- objects,
          do: {points, name}

    for %{"id" => id, "points" => points} <- traced,
        name = Enum.find_value(outlines, fn {p, name} -> same_ring?(p, points) && name end),
        into: %{},
        do: {id, name}
  end

  defp same_ring?(a, b) when is_list(a) and is_list(b) and length(a) == length(b) do
    Enum.zip_with(a, b, fn
      [x1, y1], [x2, y2]
      when is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) ->
        abs(x1 - x2) <= 0.001 and abs(y1 - y2) <= 0.001

      _, _ ->
        false
    end)
    |> Enum.all?()
  end

  defp same_ring?(_a, _b), do: false

  @doc "The picks to add: the ones switched on that aren't in the scene yet, in trace order."
  def trace_chosen(traced, picks, in_scene) do
    for %{"id" => id} <- traced,
        p = picks[id],
        p["on"],
        not Map.has_key?(in_scene, id),
        do: %{"id" => id, "name" => p["name"], "thickness" => p["thickness"]}
  end

  @doc """
  Folds the pick list form into `picks`. A row sends `on` as "true" or
  "false"; a thickness is kept as typed until it's a number above 0.
  """
  def merge_picks(picks, form) do
    Enum.reduce(form, picks, fn {id, row}, acc ->
      old = Map.get(acc, id, %{"on" => true, "name" => "", "thickness" => 10})

      new =
        old
        |> put_if(row, "on", &(&1 == "true"))
        |> put_if(row, "name", &String.trim/1)
        |> put_if(row, "thickness", &thickness(&1, old["thickness"]))

      Map.put(acc, id, new)
    end)
  end

  defp put_if(map, row, key, fun),
    do: if(Map.has_key?(row, key), do: Map.put(map, key, fun.(row[key])), else: map)

  defp thickness(raw, old) do
    case num(raw) do
      {:ok, v} when v > 0 -> v
      _ -> old
    end
  end

  @mesh_exts ~w(.stl .obj .ply .glb .gltf .off .usdz .usd .3mf)
  @step_exts ~w(.step .stp)

  def mesh_exts, do: @mesh_exts

  def step_exts, do: @step_exts

  @doc "Accepted file formats for Add mesh / import object: unbounded locally, meshes+STEP hosted."
  def import_accept do
    if Clay.Hosted.enabled?(), do: @mesh_exts ++ @step_exts, else: :any
  end

  def mesh_file?(path), do: String.downcase(Path.extname(path)) in @mesh_exts
  def step_file?(path), do: String.downcase(Path.extname(path)) in @step_exts

  @doc """
  Normalizes an upload away from Main, then chooses its name and publishes the
  mesh and object under History and Scene. The objects argument is kept for
  callers; naming always uses the scene read inside the critical section.
  `form["mm"]` and `form["axis"]` set a known real size for scans without scale.
  """
  def import_mesh(%Project{} = project, _objects, upload, form, update) do
    stage = Project.path(project, "out/import-#{Ecto.UUID.generate()}")
    File.mkdir_p!(stage)

    try do
      scale =
        case num(form["mm"] || "") do
          {:ok, mm} when mm > 0 -> ["--known-length", to_string(mm), "--axis", axis(form["axis"])]
          _ -> []
        end

      with {:ok, input} <- loadable(stage, upload, update),
           _ = update.(stage: "normalizing to mm, Z up"),
           {:ok, done} <-
             Cli.py(
               [
                 "normalize",
                 "--input",
                 input,
                 "--out-stl",
                 Path.join(stage, "mesh.stl"),
                 "--out-glb",
                 Path.join(stage, "mesh.glb")
               ] ++ scale
             ) do
        History.hold(project, "user", fn _save ->
          publish_mesh(project, upload, form, stage, done)
        end)
      end
    after
      File.rm_rf(stage)
    end
  end

  defp publish_mesh(project, upload, form, stage, done) do
    Scene.hold(project, fn _replace ->
      with {:ok, scene} <- Scene.read(project) do
        name =
          present(form["name"]) ||
            upload |> Path.basename() |> Path.rootname() |> String.replace(~r/^\d+_(?:\d+_)?/, "")

        id =
          unique_id(scene.objects, name, fn id ->
            Enum.any?(~w(stl glb), &File.exists?(Project.path(project, "objects/#{id}.#{&1}")))
          end)

        stl = Project.path(project, "objects/#{id}.stl")
        glb = Project.path(project, "objects/#{id}.glb")

        attrs = %{
          "id" => id,
          "name" => name,
          "role" => role(form["role"], "reference"),
          "source" => %{"type" => "mesh", "file" => Path.relative_to(stl, project.dir)},
          "parent" => blank_nil(form["parent"])
        }

        object = Object.from_map(Scene.part_color(attrs, scene.objects))
        next = %{scene | objects: scene.objects ++ [object]}

        with :ok <- Scene.validate(next) do
          File.mkdir_p!(Path.dirname(stl))

          result =
            with :ok <- File.rename(Path.join(stage, "mesh.stl"), stl),
                 :ok <- File.rename(Path.join(stage, "mesh.glb"), glb),
                 :ok <- Scene.save(project, next) do
              {:ok, object, Map.merge(done, %{"stl" => stl, "glb" => glb})}
            end

          if match?({:error, _}, result), do: Enum.each([stl, glb], &File.rm/1)
          result
        end
      end
    end)
  end

  defp loadable(stage, path, update) do
    if String.downcase(Path.extname(path)) in ~w(.usdz .usd) do
      update.(stage: "converting USDZ")
      out = Path.join(stage, "input.obj")

      with {:ok, %{"output" => output}} <-
             Cli.capture(["convert", "--input", path, "--output", out]),
           do: {:ok, output}
    else
      {:ok, path}
    end
  end

  @doc "Copies an upload into `.clay/objects/src`, keeping its extension with a collision-proof name."
  def store_mesh_upload(%Project{} = project, tmp, client_name) do
    with :ok <- Clay.Uploads.Validation.validate(tmp, client_name) do
      store_validated_mesh(project, tmp, client_name)
    end
  end

  defp store_validated_mesh(project, tmp, client_name) do
    dir = Project.path(project, "objects/src")
    File.mkdir_p!(dir)
    base = client_name |> Path.basename() |> String.replace(~r/[^\w.\-]+/, "_")
    seq = System.unique_integer([:positive, :monotonic])
    dest = Path.join(dir, "#{System.os_time(:millisecond)}_#{seq}_#{base}")
    File.cp!(tmp, dest)
    dest
  end

  @doc """
  Imports a STEP file through the `step_import` plugin when available.
  Returns `{:ok, name}` on success or `{:error, message}` if the plugin
  is unavailable or fails (the stored STEP file in `.clay/media` remains intact).
  """
  def import_step(%Project{} = project, stored_path, form, update) do
    rel = Path.relative_to(stored_path, project.dir)
    update.(stage: "importing STEP #{Path.basename(stored_path)}")

    args = %{
      "plugin" => "step_import",
      "inputs" => %{"file" => rel},
      "params" => %{"role" => role(form["role"], "reference")}
    }

    args =
      case present(form["name"]) do
        nil -> args
        name -> Map.put(args, "name", name)
      end

    case Clay.Plugins.run(project, args, source: :user) do
      {:ok, run} -> {:ok, run["summary"] || Path.basename(stored_path)}
      {:error, reason} -> {:error, reason}
    end
  end

  ## A scene.json that doesn't load

  @doc """
  Renames `.clay/scene.json` to `.clay/scene.broken-<time>.json`, so the
  project starts again from its default scene and nothing is lost.
  """
  def set_aside_scene(%Project{} = project) do
    Scene.hold(project, fn _replace ->
      name = "scene.broken-#{Calendar.strftime(NaiveDateTime.local_now(), "%Y%m%d-%H%M%S")}.json"

      case File.rename(Scene.path(project), Project.path(project, name)) do
        :ok ->
          {:ok, name}

        {:error, reason} ->
          {:error, "Couldn't move .clay/scene.json: #{:file.format_error(reason)}"}
      end
    end)
  end

  ## Viewer snapshots

  @doc "Saves a viewer snapshot as `.clay/media/view_<ts>.png`; returns its project-relative path."
  def store_snapshot(%Project{} = project, "data:image/png;base64," <> data) do
    case Base.decode64(data, ignore: :whitespace) do
      {:ok, <<0x89, "PNG", _::binary>> = png} ->
        path = Path.join(Project.media_dir(project), "view_#{System.os_time(:millisecond)}.png")
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, png)
        {:ok, Path.relative_to(path, project.dir)}

      _ ->
        :error
    end
  end

  def store_snapshot(_project, _data), do: :error

  @doc """
  One line telling the agent what the user was looking at: the camera as
  azimuth and elevation (the angles `look` takes), the motion time, the
  selected object, the section cut in `look`'s terms (which side it keeps) and
  a measurement between two points.

  Close up the viewer magnifies instead of moving the camera in, so the
  distance is the camera's divided by its `zoom`: the distance an unmagnified
  camera would show the same view from.
  """
  def view_note(path, snapshot, objects) do
    camera =
      with %{"position" => [_, _, _] = pos, "target" => [_, _, _] = target} = cam <-
             snapshot["camera"],
           [dx, dy, dz] = Enum.zip_with(pos, target, &(&1 - &2)),
           dist when dist > 0 <- :math.sqrt(dx * dx + dy * dy + dz * dz) do
        azimuth = :math.atan2(dy, dx) * 180 / :math.pi()
        azimuth = if azimuth < 0, do: azimuth + 360, else: azimuth
        elevation = :math.asin(dz / dist) * 180 / :math.pi()

        "camera at azimuth #{round(azimuth)}°, elevation #{round(elevation)}°, #{round(dist / magnification(cam))} mm from (#{Enum.map_join(target, ", ", &round/1)})"
      else
        _ -> "camera unknown"
      end

    t =
      if is_number(snapshot["t"]) and snapshot["t"] > 0,
        do: ", motion at t = #{Float.round(snapshot["t"] * 1.0, 2)}",
        else: ""

    selected =
      case Enum.find(objects, &(&1.id == snapshot["selected"])) do
        nil -> "nothing selected"
        o -> "selected: #{o.id} (#{o.name}, #{o.role})"
      end

    extras =
      for note <- [section_note(snapshot["section"]), measure_note(snapshot["measure"])],
          note,
          do: "; #{note}"

    "[Viewer snapshot #{Path.basename(path)}: #{camera}#{t}; #{selected}#{extras}.]"
  end

  # The viewer magnifies 1x to 250x (navigation.js MAX_ZOOM). Nothing else is a
  # magnification it sends, and a tiny one would overflow the division.
  defp magnification(%{"zoom" => zoom}) when is_number(zoom) and zoom >= 1, do: min(zoom, 250)
  defp magnification(_camera), do: 1

  defp section_note(%{"axis" => axis, "offset" => offset, "keep" => keep})
       when axis in @axes and keep in ~w(above below) and is_number(offset) do
    at = mm(offset)

    "section #{axis} = #{at} mm, keeping #{axis} #{if keep == "above", do: ">=", else: "<="} #{at} (keep: #{keep})"
  end

  defp section_note(_section), do: nil

  defp measure_note(%{"a" => [_, _, _] = a, "b" => [_, _, _] = b, "mm" => d}) when is_number(d) do
    if Enum.all?(a ++ b, &is_number/1),
      do:
        "measured #{mm(d)} mm between (#{Enum.map_join(a, ", ", &mm/1)}) and (#{Enum.map_join(b, ", ", &mm/1)})"
  end

  defp measure_note(_measure), do: nil

  defp mm(v), do: :erlang.float_to_binary(v * 1.0, decimals: 1)

  ## Values

  @doc "Parses a number input. Whole numbers come back as integers so scene.json stays tidy."
  def num(raw) when is_number(raw), do: {:ok, tidy(raw)}

  def num(raw) when is_binary(raw) do
    case Float.parse(String.trim(raw)) do
      {f, ""} -> {:ok, tidy(f)}
      _ -> :error
    end
  end

  def num(_raw), do: :error

  def tidy(v) when is_integer(v), do: v
  def tidy(v) when is_float(v), do: if(v == Float.round(v), do: trunc(v), else: Float.round(v, 4))

  def vec3([_, _, _] = v), do: Enum.map(v, &tidy(&1 * 1.0))
  def vec3(_), do: [0, 0, 0]

  defp put_axis(vec, axis, v), do: List.replace_at(vec3(vec), index(axis), v)

  defp index("x"), do: 0
  defp index("y"), do: 1
  defp index("z"), do: 2

  defp wrap_degrees(v) when v > 180, do: v - 360
  defp wrap_degrees(v) when v <= -180, do: v + 360
  defp wrap_degrees(v), do: v

  defp dim(raw, default) do
    case num(raw || "") do
      {:ok, v} when v > 0 -> v
      _ -> default
    end
  end

  defp role(role, default), do: if(role in Object.pickable_roles(), do: role, else: default)
  defp axis(axis) when axis in ~w(x y z longest), do: axis
  defp axis(_), do: "longest"

  defp present(nil), do: nil

  defp present(s) do
    case String.trim(s) do
      "" -> nil
      s -> s
    end
  end

  def blank_nil(v) when v in [nil, ""], do: nil
  def blank_nil(v), do: v
end
