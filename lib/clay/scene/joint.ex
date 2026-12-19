defmodule Clay.Scene.Joint do
  @moduledoc """
  How two scene objects connect: the `joints` list of `.clay/scene.json`.
  The format, the joint types and what each one promises are specified in
  docs/ASSEMBLY.md section 3.1; compliant joints (`flex`, `flexure`, the
  connector rule) in docs/COMPLIANCE.md section 3.

  `Clay.Scene.validate/1` calls `errors/2`, so a broken joint fails the load
  like a broken object does. `resolve/2` fills the defaults a joint takes from
  its `a`'s motion path.
  """

  alias Clay.Scene.{Math, Object, Volume}

  @types ~w(glue screw press snap magnet rests slide hinge detent spring flexure thread)
  @fields ~w(id type a b purpose hardware axis origin travel removable retained_by flex pitch)
  @flex_fields ~w(body kind repeat cycles material length thickness width deflection axis bend
                  lead_angle return_angle layout theta sharp_turns)
  # A printed spring's shape, which the beam table needs (docs/COMPLIANCE.md 4.5).
  @layouts ~w(serpentine cantilever fixed_guided spiral coil)
  # The kinds of compliant feature each joint type takes (docs/COMPLIANCE.md 2 and 3.1).
  @kinds %{
    "snap" => ~w(cantilever annular clip torsion),
    "detent" => ~w(cantilever annular torsion),
    "press" => ~w(fins crush_ribs),
    "spring" => ~w(spring),
    "flexure" => ~w(living_hinge spring bistable)
  }
  @default_kind %{"snap" => "cantilever", "detent" => "cantilever"}
  @repeats ~w(detent flexure spring)
  # A flex body may be a third part only when one of these fixes it to an end.
  @rooting ~w(glue screw press)
  @id ~r/\A[a-z0-9_]+\z/
  @retainer_words ~w(gravity friction none)

  # Which fields each type takes; the rest are errors, so a typo can't be silently ignored.
  @allowed %{
    "hardware" => ~w(screw magnet spring press hinge),
    "axis" => ~w(slide hinge spring press snap detent flexure thread),
    "origin" => ~w(hinge flexure spring thread),
    "travel" => ~w(slide hinge spring flexure thread),
    "pitch" => ~w(thread),
    "removable" => ~w(slide hinge rests),
    "retained_by" => ~w(slide hinge),
    "flex" => ~w(snap detent press spring flexure)
  }
  @needs_hardware ~w(screw magnet)

  @doc "Every joint type docs/ASSEMBLY.md defines."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "The `flex` kinds each joint type takes (docs/COMPLIANCE.md 3.1)."
  @spec kinds() :: %{String.t() => [String.t()]}
  def kinds, do: @kinds

  @doc "The fields a joint may have."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc """
  Every problem with `joints` (string-keyed maps, as in scene.json) given the
  scene's objects, each as a sentence prefixed with the joint's id. `[]` when
  they are fine.
  """
  @spec errors([map()], [Object.t()]) :: [String.t()]
  def errors(joints, objects) do
    by_id = Map.new(objects, &{&1.id, &1})

    dupes =
      for {id, n} <- joints |> Enum.map(&label/1) |> Enum.frequencies(),
          n > 1,
          do: "#{id}: two joints have this id"

    dupes ++ Enum.flat_map(joints, &joint_errors(&1, joints, by_id))
  end

  defp label(%{"id" => id}) when is_binary(id), do: id
  defp label(j), do: inspect(j["id"])

  defp joint_errors(%{} = j, joints, objects) do
    id = label(j)

    [
      id_error(j["id"]),
      unknown_fields(j),
      type_error(j["type"]),
      end_errors(j, objects),
      purpose_error(j["purpose"]),
      allowed_errors(j),
      hardware_errors(j, objects),
      vector_error(j, "axis"),
      vector_error(j, "origin"),
      required_errors(j, objects),
      travel_error(j["travel"]),
      boolean_error(j, "removable"),
      retained_error(j, joints),
      flex_errors(j["flex"], j["type"], objects),
      connector_error(j, joints)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&"#{id}: #{&1}")
  end

  defp joint_errors(other, _joints, _objects),
    do: ["joint #{inspect(other)} must be a JSON object"]

  defp id_error(id) when is_binary(id),
    do: if(Regex.match?(@id, id), do: nil, else: "id must match [a-z0-9_]+")

  defp id_error(_), do: "missing id"

  defp unknown_fields(j) do
    case Map.keys(j) -- @fields do
      [] -> nil
      extra -> "unknown fields #{Enum.join(extra, ", ")} (known: #{Enum.join(@fields, ", ")})"
    end
  end

  defp type_error(t) when t in @types, do: nil
  defp type_error(nil), do: "missing type (#{Enum.join(@types, ", ")})"
  defp type_error(t), do: "unknown type #{inspect(t)} (#{Enum.join(@types, ", ")})"

  defp end_errors(j, objects) do
    a = j["a"]
    b = j["b"]

    [
      end_error("a", a, objects),
      if(not (j["type"] == "flexure" and is_nil(b)), do: end_error("b", b, objects)),
      if(is_binary(a) and a == b, do: "a and b must be different objects"),
      case objects[a] do
        %Object{role: "context"} -> "a (#{a}) is context, which can only be b"
        _ -> nil
      end,
      for(%Object{role: "volume"} = v <- [objects[a], objects[b]], do: volume_end(v, objects))
    ]
  end

  # A volume is a change to its part, so the part is what joins.
  defp volume_end(v, objects) do
    case Volume.of(%Clay.Scene{objects: Map.values(objects)}, v) do
      nil -> "#{v.id} is a volume: join the part it changes"
      part -> "#{v.id} is a volume on #{part}: join #{part}"
    end
  end

  defp end_error(key, nil, _objects), do: "missing #{key}"
  defp end_error(_key, id, objects) when is_map_key(objects, id), do: nil
  defp end_error(key, id, _objects), do: "#{key} #{inspect(id)} is not an object in the scene"

  defp purpose_error(p) when is_binary(p),
    do: if(String.trim(p) == "", do: "purpose is empty: say what this joint does and how")

  defp purpose_error(_), do: "missing purpose: one sentence of what this joint does and how"

  defp allowed_errors(%{"type" => type} = j) when type in @types do
    for {field, types} <- @allowed, Map.has_key?(j, field), type not in types do
      "#{field} doesn't apply to a #{type} joint (only #{Enum.join(types, ", ")})"
    end
  end

  defp allowed_errors(_), do: []

  defp hardware_errors(%{"hardware" => hw}, objects) when is_list(hw) do
    for h <- hw do
      case objects[h] do
        %Object{role: "hardware"} -> nil
        %Object{role: role} -> "hardware #{inspect(h)} is a #{role}, not a hardware object"
        nil -> "hardware #{inspect(h)} is not an object in the scene"
      end
    end
  end

  defp hardware_errors(%{"hardware" => _}, _), do: "hardware must be a list of object ids"
  defp hardware_errors(_, _), do: nil

  defp vector_error(j, key) do
    case j[key] do
      nil -> nil
      v -> unless vector?(v, key == "axis"), do: "#{key} must be three numbers#{nonzero(key)}"
    end
  end

  defp nonzero("axis"), do: ", not all zero"
  defp nonzero(_), do: ""

  defp vector?([x, y, z] = v, nonzero?) when is_number(x) and is_number(y) and is_number(z),
    do: not nonzero? or Enum.any?(v, &(&1 != 0))

  defp vector?(_, _), do: false

  defp required_errors(%{"type" => type} = j, objects) do
    [
      if(type in @needs_hardware and j["hardware"] in [nil, []],
        do: "a #{type} joint needs hardware: the #{needs(type)}"
      ),
      spring_error(j),
      flexure_errors(j),
      if(type == "hinge" and is_nil(j["axis"]), do: "a hinge needs axis (in a's own frame)"),
      if(type == "hinge" and is_nil(j["origin"]),
        do: "a hinge needs origin, a point on its axis in a's own frame"
      ),
      thread_errors(j),
      if(type in ~w(slide spring) and is_nil(j["axis"]) and is_nil(path_axis(objects[j["a"]])),
        do: "a #{type} needs axis, or a motion path on #{j["a"]} to take it from"
      ),
      if(type in ~w(snap detent) and is_nil(j["flex"]),
        do: "a #{type} needs flex: {body: the object that bends}"
      )
    ]
  end

  defp required_errors(_, _), do: []

  defp needs("screw"), do: "screws, and any nuts or inserts"
  defp needs("magnet"), do: "magnets"

  # A spring is a catalog spring (hardware) or one printed in a part (flex), not both.
  defp spring_error(%{"type" => "spring"} = j) do
    case {j["hardware"] in [nil, []], is_nil(j["flex"])} do
      {true, true} ->
        "a spring joint needs hardware (a catalog spring_compression) or flex (a printed spring with kind spring)"

      {false, false} ->
        "a spring joint takes hardware (a catalog spring) or flex (a printed spring), not both"

      _ ->
        nil
    end
  end

  defp spring_error(_), do: nil

  # A printed thread (a jar's cap): the line it turns about, how far it climbs a
  # turn, and how far it turns to come off.
  defp thread_errors(%{"type" => "thread"} = j) do
    [
      if(is_nil(j["axis"]), do: "a thread needs axis: the way a screws on, in a's own frame"),
      if(is_nil(j["origin"]), do: "a thread needs origin, a point on its axis in a's own frame"),
      cond do
        is_nil(j["pitch"]) ->
          "a thread needs pitch: mm it climbs per turn (negative for a left-hand thread)"

        not (is_number(j["pitch"]) and j["pitch"] != 0) ->
          "pitch must be a number of mm per turn, not 0"

        true ->
          nil
      end,
      case j["travel"] do
        [lo, hi] when is_number(lo) and is_number(hi) and hi > lo -> nil
        _ -> "a thread needs travel: [0, degrees] it turns before it comes off"
      end
    ]
  end

  defp thread_errors(_), do: []

  defp flexure_errors(%{"type" => "flexure"} = j) do
    hinge? = match?(%{"kind" => "living_hinge"}, j["flex"])

    [
      if(is_nil(j["flex"]),
        do: "a flexure needs flex with kind living_hinge, spring or bistable"
      ),
      if(hinge? and is_nil(j["axis"]),
        do: "a living hinge needs axis: the hinge line, in a's own frame"
      ),
      if(hinge? and is_nil(j["origin"]),
        do: "a living hinge needs origin, a point on the hinge line in a's own frame"
      ),
      if(hinge? and is_nil(j["travel"]),
        do: "a living hinge needs travel: [min, max] degrees it folds"
      )
    ]
  end

  defp flexure_errors(_), do: []

  defp travel_error(nil), do: nil

  defp travel_error([lo, hi]) when is_number(lo) and is_number(hi),
    do: if(lo > hi, do: "travel must be [min, max] with min <= max")

  defp travel_error(_), do: "travel must be [min, max] (mm, or degrees for a hinge)"

  defp boolean_error(j, key) do
    case j[key] do
      v when is_boolean(v) or is_nil(v) -> nil
      _ -> "#{key} must be true or false"
    end
  end

  defp retained_error(%{"retained_by" => by}, _joints) when by in @retainer_words, do: nil

  defp retained_error(%{"retained_by" => by, "a" => mine}, joints) when is_binary(by) do
    case Enum.find(joints, &(&1["id"] == by)) do
      nil ->
        "retained_by #{inspect(by)} is no joint here, nor gravity, friction or none (add the retaining joint first, then name it)"

      %{"a" => ^mine} ->
        nil

      %{"a" => a} ->
        "retained_by #{by} holds #{a}, not #{mine}: the retainer's a must be this joint's a"
    end
  end

  defp retained_error(%{"retained_by" => _}, _),
    do: "retained_by must be a joint id, gravity, friction or none"

  defp retained_error(_, _), do: nil

  defp flex_errors(nil, _type, _objects), do: nil

  defp flex_errors(%{} = f, type, objects) do
    [
      case Map.keys(f) -- @flex_fields do
        [] -> nil
        extra -> "flex has unknown fields #{Enum.join(extra, ", ")}"
      end,
      case f["body"] do
        nil -> "flex needs body: the object that bends"
        b when is_map_key(objects, b) -> nil
        b -> "flex body #{inspect(b)} is not an object in the scene"
      end,
      kind_error(f["kind"], type),
      for k <- ~w(length thickness width deflection), f[k] != nil, not positive?(f[k]) do
        "flex #{k} must be a positive number (mm)"
      end,
      for k <- ~w(axis bend), f[k] != nil, not vector?(f[k], true) do
        "flex #{k} must be three numbers, not all zero"
      end,
      for k <- ~w(lead_angle return_angle), f[k] != nil, not angle?(f[k]) do
        "flex #{k} must be degrees between 0 and 180"
      end,
      if(f["repeat"] != nil and not is_boolean(f["repeat"]),
        do: "flex repeat must be true or false"
      ),
      if(f["cycles"] != nil and not (is_integer(f["cycles"]) and f["cycles"] > 0),
        do: "flex cycles must be a whole number of flexes, over 0"
      ),
      if(f["layout"] != nil and f["layout"] not in @layouts,
        do: "flex layout must be one of #{Enum.join(@layouts, ", ")}"
      ),
      if(f["theta"] != nil and not (is_number(f["theta"]) and f["theta"] >= 0),
        do: "flex theta must be degrees, 0 or more (a spiral spring's wind-up)"
      ),
      boolean_error(f, "sharp_turns") && "flex " <> boolean_error(f, "sharp_turns"),
      material_error(f["material"]),
      print_material_error(f["material"], objects[f["body"]])
    ]
  end

  defp flex_errors(_, _type, _objects), do: "flex must be an object"

  defp kind_error(nil, type) when is_map_key(@default_kind, type), do: nil

  defp kind_error(nil, type) when is_map_key(@kinds, type),
    do: "flex needs kind for a #{type} joint (#{Enum.join(@kinds[type], ", ")})"

  defp kind_error(kind, type) when is_map_key(@kinds, type) do
    unless kind in @kinds[type],
      do:
        "flex kind #{inspect(kind)} doesn't fit a #{type} joint (#{Enum.join(@kinds[type], ", ")})"
  end

  defp kind_error(_kind, _type), do: nil

  defp positive?(n), do: is_number(n) and n > 0

  # The flex body bends, so it must be one of the joint's ends, or fixed to one
  # by glue, a screw or a press fit. A snap pin between two parts is a
  # connector: one joint per part it clicks into (docs/COMPLIANCE.md 3.2).
  defp connector_error(%{"flex" => %{"body" => body}, "a" => a} = j, joints)
       when is_binary(body) do
    b = j["b"]

    cond do
      body in [a, b] -> nil
      Enum.any?([a, b], &rooted?(body, &1, joints)) -> nil
      j["type"] in ~w(snap detent) -> connector_text(body, a, b, j["type"])
      true -> "flex body #{body} is neither a nor b, nor glued, screwed or pressed to either"
    end
  end

  defp connector_error(_j, _joints), do: nil

  defp rooted?(_body, nil, _joints), do: false

  defp rooted?(body, part, joints) do
    Enum.any?(joints, fn k ->
      k["type"] in @rooting and Enum.sort([k["a"], k["b"]]) == Enum.sort([body, part])
    end)
  end

  defp connector_text(body, a, b, type) do
    "flex body #{body} is neither a nor b. A connector that clicks into two parts needs a " <>
      "#{type} joint to each: #{body} into #{b} (a: #{body}, b: #{b}) and #{a} onto #{body} " <>
      "(a: #{a}, b: #{body}), both with flex body #{body}."
  end

  defp angle?(a), do: is_number(a) and a > 0 and a <= 180

  defp material_error(nil), do: nil

  defp material_error(m) when is_binary(m) do
    known = materials()

    if known == [] or m in known,
      do: nil,
      else: "flex material #{m} is not one of #{Enum.join(known, ", ")}"
  end

  defp material_error(_), do: "flex material must be a material key"

  # The beam is checked in the material its body prints in, so the check and the
  # print files can't disagree: a PETG beam on a part exported as PLA would pass
  # the check and then crack.
  defp print_material_error(m, %{id: id} = body) when is_binary(m) do
    printed = (Map.get(body, :print) || %{})["material"] || "pla"

    if m != printed,
      do:
        "flex material #{m} isn't what #{id} prints in (#{printed}). Leave flex material out, " <>
          "or set #{id}'s print.material to #{m} if the user wants it printed in #{m}"
  end

  defp print_material_error(_m, _body), do: nil

  defp materials, do: Clay.Hardware.materials() |> Map.keys() |> Enum.sort()

  ## Defaults

  @doc """
  The joint with its defaults filled in (docs/ASSEMBLY.md 3.1): a slide or
  spring without `axis` takes the direction of `a`'s first motion keyframe;
  `travel` comes from `a`'s motion path (its length along the axis, or its
  angle about a hinge's axis), else `[0, 0]`; `removable` is false (true for
  rests); `retained_by` is `"none"`; a flex's `kind` is `cantilever` for snaps
  and detents, and its `repeat` is true for detents, flexures and springs,
  false otherwise. Nothing else in `flex` is filled: Clay measures the sizes
  and angles. Adds `"from_path": true` when the axis or travel came from the
  motion path.
  """
  @spec resolve(map(), [Object.t()] | %{String.t() => Object.t()}) :: map()
  def resolve(%{} = j, objects) when is_list(objects),
    do: resolve(j, Map.new(objects, &{&1.id, &1}))

  def resolve(%{"type" => type} = j, %{} = objects) do
    a = objects[j["a"]]
    path_axis = path_axis(a)

    axis =
      cond do
        j["axis"] -> j["axis"]
        type in ~w(slide spring) -> path_axis
        true -> nil
      end

    {travel, from_path} =
      cond do
        is_list(j["travel"]) -> {j["travel"], false}
        type in ~w(slide spring) and axis -> path_travel(a, axis)
        type == "hinge" and axis -> path_angle(a, axis)
        type in ~w(slide spring hinge) -> {[0, 0], false}
        true -> {nil, false}
      end

    j
    |> put_new("axis", axis)
    |> put_new("travel", travel)
    |> put_new("removable", if(type in ~w(slide hinge rests), do: type == "rests"))
    |> put_new("retained_by", if(type in ~w(slide hinge), do: "none"))
    |> Map.update("flex", nil, &flex_defaults(&1, type))
    |> put_new("from_path", if(from_path or (is_nil(j["axis"]) and axis != nil), do: true))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp put_new(map, _key, nil), do: map
  defp put_new(map, key, value), do: Map.put_new(map, key, value)

  defp flex_defaults(nil, _type), do: nil

  defp flex_defaults(%{} = f, type) do
    f
    |> put_new("kind", @default_kind[type])
    |> Map.put_new("repeat", type in @repeats)
  end

  defp flex_defaults(other, _type), do: other

  # The direction of an object's first motion keyframe, in its own frame.
  defp path_axis(%Object{motion: %{"path" => [first | _]}}) do
    case first["translate"] do
      [x, y, z] = v when is_number(x) and is_number(y) and is_number(z) ->
        if Enum.any?(v, &(&1 != 0)), do: normalize(v)

      _ ->
        nil
    end
  end

  defp path_axis(_), do: nil

  defp path_travel(%Object{motion: %{"path" => [_ | _] = path}}, axis) do
    [x, y, z] = List.last(path)["translate"] || [0, 0, 0]
    [ax, ay, az] = normalize(axis)
    s = x * ax + y * ay + z * az
    {Enum.sort([0, Float.round(s * 1.0, 3)]), true}
  end

  defp path_travel(_, _), do: {[0, 0], false}

  # A hinge's travel from its motion path: the last keyframe's turn about the hinge axis.
  defp path_angle(%Object{motion: %{"path" => [_ | _] = path}}, axis) do
    rot = List.last(path)["rotate"] || [0, 0, 0]
    m = Math.from_transform(%{"translate" => [0, 0, 0], "rotate" => rot})
    [a, b, c, _, d, e, f, _, g, h, i | _] = m
    angle = :math.acos(max(-1.0, min(1.0, (a + e + i - 1) / 2)))
    [ax, ay, az] = normalize(axis)
    # sin(angle) * rotation axis = (h - f, c - g, d - b) / 2
    sign = if (h - f) * ax + (c - g) * ay + (d - b) * az < 0, do: -1, else: 1
    deg = Float.round(sign * angle * 180 / :math.pi(), 2)
    {Enum.sort([0, deg]), deg != 0}
  end

  defp path_angle(_, _), do: {[0, 0], false}

  defp normalize([x, y, z]) do
    n = :math.sqrt(x * x + y * y + z * z)
    Enum.map([x, y, z], &Float.round(&1 / n, 6))
  end
end
