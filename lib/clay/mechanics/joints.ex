defmodule Clay.Mechanics.Joints do
  @moduledoc """
  Changing and describing a scene's joints (docs/ASSEMBLY.md 3.1). Changes go
  through `Clay.Scene.change_joints/2`, so they are validated and serialized
  with every other scene change.
  """

  alias Clay.{Project, Scene}
  alias Clay.Scene.{Joint, Math, Object}

  @fixed ~w(glue screw press snap magnet thread)

  @doc """
  Creates or replaces joint `attrs["id"]` with exactly the fields given
  (string keys, as in scene.json; nil values are left out). Returns the joint
  as saved.
  """
  @spec put(Project.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def put(%Project{} = project, %{} = attrs) do
    joint =
      for {k, v} <- attrs, k = to_string(k), k in Joint.fields(), v != nil, into: %{}, do: {k, v}

    case joint["id"] do
      id when is_binary(id) and id != "" ->
        with {:ok, _} <-
               Scene.change_joints(project, fn joints ->
                 {:ok, replace(joints, joint)}
               end),
             do: {:ok, joint}

      _ ->
        {:error, "a joint needs an id"}
    end
  end

  defp replace(joints, %{"id" => id} = joint) do
    if Enum.any?(joints, &(&1["id"] == id)),
      do: Enum.map(joints, &if(&1["id"] == id, do: joint, else: &1)),
      else: joints ++ [joint]
  end

  @doc "Removes joint `id`, and drops it from any `retained_by` that named it."
  @spec remove(Project.t(), String.t()) :: :ok | {:error, String.t()}
  def remove(%Project{} = project, id) when is_binary(id) do
    result =
      Scene.change_joints(project, fn joints ->
        if Enum.any?(joints, &(&1["id"] == id)) do
          {:ok,
           for j <- joints, j["id"] != id do
             if j["retained_by"] == id, do: Map.delete(j, "retained_by"), else: j
           end}
        else
          {:error,
           "no joint #{id} (joints: #{joints |> Enum.map(& &1["id"]) |> Enum.join(", ")})"}
        end
      end)

    with {:ok, _} <- result, do: :ok
  end

  @doc """
  One line per joint, defaults filled in:
  `tray_slide slide tray on main, -Y 0..160 mm, removable, retained by tray_click`.
  """
  @spec describe(Scene.t()) :: [String.t()]
  def describe(%Scene{} = scene), do: Enum.map(scene.joints, &line(&1, scene))

  @doc "A joint in words: `slide tray on main, -Y 0..160 mm, removable, retained by tray_click`."
  @spec line(map(), Scene.t()) :: String.t()
  def line(j, %Scene{} = scene) do
    "#{j["id"]} " <> words(j, scene)
  end

  @doc "The joint without its id, for a header line."
  @spec words(map(), Scene.t()) :: String.t()
  def words(j, %Scene{} = scene) do
    r = Joint.resolve(j, scene.objects)

    [
      ends(r) <> hardware(r),
      motion(r),
      if(r["removable"] == true and r["type"] != "rests", do: "removable"),
      retained(r),
      flex(r["flex"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp ends(%{"type" => "flexure", "a" => a} = r),
    do: "flexure in #{a}" <> if(r["b"], do: " acting on #{r["b"]}", else: "")

  defp ends(r), do: "#{r["type"]} #{r["a"]} on #{r["b"]}"

  defp hardware(%{"hardware" => [_ | _] = hw}), do: " [#{Enum.join(hw, ", ")}]"
  defp hardware(_), do: ""

  defp motion(%{"type" => t, "axis" => axis, "travel" => [lo, hi]}) when t in ~w(slide spring),
    do: "#{axis_word(axis)} #{num(lo)}..#{num(hi)} mm"

  defp motion(%{"type" => t, "axis" => axis, "travel" => [lo, hi]} = r)
       when t in ~w(hinge flexure),
       do: "about #{axis_word(axis)} through #{vec(r["origin"])} #{num(lo)}..#{num(hi)}°"

  defp motion(%{"type" => "thread", "axis" => axis, "travel" => [lo, hi], "pitch" => p} = r),
    do:
      "on along #{axis_word(axis)} through #{vec(r["origin"])}, #{num(abs(p))} mm a turn " <>
        "(#{if p > 0, do: "right", else: "left"}-hand), off in #{num(lo)}..#{num(hi)}°"

  defp motion(_), do: nil

  defp retained(%{"type" => t, "retained_by" => by}) when t in ~w(slide hinge) do
    case by do
      "none" -> "nothing holds it at rest"
      "gravity" -> "held by gravity"
      "friction" -> "held by friction"
      id -> "retained by #{id}"
    end
  end

  defp retained(_), do: nil

  # Who bends, as what, how often; Clay measures the sizes, so only the hints the agent gave
  # are repeated, marked as hints.
  defp flex(%{"body" => body} = f) do
    use =
      cond do
        is_integer(f["cycles"]) -> "#{f["cycles"]} flexes"
        f["repeat"] == true -> "reused"
        true -> "once"
      end

    hints =
      for k <- ~w(deflection length thickness width), is_number(f[k]), do: "#{k} #{num(f[k])}"

    hint = if hints == [], do: "", else: "; hints: " <> Enum.join(hints, ", ") <> " mm"
    "#{body} bends (#{f["kind"] || "cantilever"}, #{use}#{hint})"
  end

  defp flex(_), do: nil

  @axes %{
    [1, 0, 0] => "+X",
    [-1, 0, 0] => "-X",
    [0, 1, 0] => "+Y",
    [0, -1, 0] => "-Y",
    [0, 0, 1] => "+Z",
    [0, 0, -1] => "-Z"
  }

  defp axis_word([x, y, z] = v) do
    n = :math.sqrt(x * x + y * y + z * z)

    Enum.find_value(@axes, vec(v), fn {[a, b, c], word} ->
      if n > 0 and abs((a * x + b * y + c * z) / n - 1) < 1.0e-6, do: word
    end)
  end

  defp axis_word(_), do: "?"

  defp vec([_, _, _] = v), do: "[" <> Enum.map_join(v, ", ", &num/1) <> "]"
  defp vec(_), do: "[0, 0, 0]"

  defp num(n) when is_float(n) do
    r = Float.round(n, 2)
    if r == trunc(r), do: Integer.to_string(trunc(r)), else: Float.to_string(r)
  end

  defp num(n), do: to_string(n)

  @doc """
  Gives a slide's or hinge's `a` a motion path played from the joint, when it
  has none, so the viewer, `look` with `t` and the guide's check step can show
  it moving: a slide out to the far end of its travel, a hinge open about its
  axis in 15° keyframes. Returns a sentence for the tool's reply, or nil when
  nothing changed.
  """
  @spec ensure_motion(Project.t(), map()) :: String.t() | nil
  def ensure_motion(%Project{} = project, %{"a" => a} = joint) do
    with %Object{motion: m} when m in [nil, %{}] <- Scene.get(Scene.load(project), a),
         %{"path" => _} = motion <- motion_path(joint),
         {:ok, _} <- Scene.update_object(project, a, %{"motion" => motion}) do
      "#{a} now has a motion path from this joint, so the viewer and the guide can show it move."
    else
      _ -> nil
    end
  end

  def ensure_motion(_project, _joint), do: nil

  @doc """
  The motion path (docs/SCENES.md, Motion) that plays a slide or hinge joint,
  in `a`'s own frame, or nil.
  """
  @spec motion_path(map()) :: map() | nil
  def motion_path(%{"type" => "slide", "axis" => [_, _, _] = axis, "travel" => [lo, hi]}) do
    d = far_end(lo, hi)
    u = unit(axis)

    if d != 0 and u,
      do: %{"path" => [%{"translate" => Enum.map(u, &Float.round(&1 * d, 3))}]}
  end

  def motion_path(%{"type" => "hinge", "axis" => [_, _, _] = axis, "travel" => [lo, hi]} = j) do
    angle = far_end(lo, hi)
    u = unit(axis)
    origin = Enum.map(j["origin"] || [0, 0, 0], &(&1 * 1.0))

    if angle != 0 and u do
      n = max(1, ceil(abs(angle) / 15))

      path =
        for k <- 1..n do
          Math.decompose(about(u, origin, angle * k / n))
        end

      %{"path" => unwrap(path)}
    end
  end

  # A thread comes off unscrewing: turning back about its axis while it backs out
  # `pitch` mm a turn (a right-hand thread, pitch > 0, turns about -axis).
  def motion_path(
        %{"type" => "thread", "axis" => [_, _, _] = axis, "travel" => [_, hi], "pitch" => p} = j
      )
      when is_number(hi) and hi > 0 and is_number(p) and p != 0 do
    u = unit(axis)
    origin = Enum.map(j["origin"] || [0, 0, 0], &(&1 * 1.0))

    if u do
      n = max(1, ceil(hi / 15))

      path =
        for k <- 1..n do
          deg = hi * k / n
          back = Enum.map(u, &(-&1 * abs(p) * deg / 360))

          about(u, origin, if(p > 0, do: -deg, else: deg))
          |> Math.decompose()
          |> Map.update!("translate", &Enum.zip_with(&1, back, fn t, d -> t + d end))
        end

      %{"path" => unwrap(path)}
    end
  end

  def motion_path(_joint), do: nil

  defp far_end(lo, hi) when is_number(lo) and is_number(hi),
    do: if(hi > 0 or lo == 0, do: hi * 1.0, else: lo * 1.0)

  defp far_end(_, _), do: 0

  defp unit(v) do
    n = :math.sqrt(Enum.sum(Enum.map(v, &(&1 * &1))))
    if n > 1.0e-9, do: Enum.map(v, &(&1 / n))
  end

  # Rotation by `deg` about the line through `o` along unit `u` (right-handed).
  defp about([x, y, z], o, deg) do
    t = deg * :math.pi() / 180
    {c, s} = {:math.cos(t), :math.sin(t)}
    k = 1 - c

    r = [
      [c + x * x * k, x * y * k - z * s, x * z * k + y * s],
      [y * x * k + z * s, c + y * y * k, y * z * k - x * s],
      [z * x * k - y * s, z * y * k + x * s, c + z * z * k]
    ]

    shift = Enum.zip_with(o, Enum.map(r, &dot(&1, o)), &(&1 - &2))

    r
    |> Enum.zip(shift)
    |> Enum.flat_map(fn {row, t} -> row ++ [t] end)
    |> Kernel.++([0.0, 0.0, 0.0, 1.0])
  end

  defp dot(a, b), do: a |> Enum.zip_with(b, &*/2) |> Enum.sum()

  # Keyframes interpolate Euler angles linearly: keep each within 180° of the last.
  defp unwrap(path) do
    path
    |> Enum.map_reduce([0.0, 0.0, 0.0], fn %{"rotate" => rot} = kf, prev ->
      rot = Enum.zip_with(rot, prev, fn a, p -> a + 360 * Float.round((p - a) / 360) end)
      {%{kf | "rotate" => Enum.map(rot, &Float.round(&1, 3))}, rot}
    end)
    |> elem(0)
    |> Enum.map(fn kf ->
      Map.update!(kf, "translate", fn t -> Enum.map(t, &Float.round(&1, 3)) end)
    end)
  end

  @doc """
  Parts no joint holds (they are neither a joint's `a` nor either side of a
  fixed joint) and hardware no joint lists, as `[{id, role}]`. Test prints
  and context are left out.
  """
  @spec unheld(Scene.t()) :: [{String.t(), String.t()}]
  def unheld(%Scene{} = scene) do
    held =
      MapSet.new(
        Enum.flat_map(scene.joints, fn j ->
          if j["type"] in @fixed, do: [j["a"], j["b"]], else: [j["a"]]
        end)
      )

    listed = MapSet.new(Enum.flat_map(scene.joints, &(&1["hardware"] || [])))
    ground = ground_part(scene)

    for %Object{} = o <- scene.objects,
        o.id != ground,
        not Clay.Mechanics.Spec.test_print?(o),
        (o.role == "part" and o.id not in held) or (o.role == "hardware" and o.id not in listed),
        do: {o.id, o.role}
  end

  # Without context, the first root part is ground and needs no joint.
  defp ground_part(scene) do
    unless Enum.any?(scene.objects, &(&1.role == "context")) do
      case Enum.find(
             scene.objects,
             &(&1.role == "part" and is_nil(&1.parent) and not Clay.Mechanics.Spec.test_print?(&1))
           ) do
        %Object{id: id} -> id
        nil -> nil
      end
    end
  end
end
