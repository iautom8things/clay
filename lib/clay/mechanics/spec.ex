defmodule Clay.Mechanics.Spec do
  @moduledoc """
  Builds the `clay-py mechanics` spec (docs/ASSEMBLY.md 3.5) from a scene and
  its last render: bodies with every copy's world matrix, the fixed links that
  make groups, ground, joints with their axes in the world, motion frames,
  materials and limits. Also the input hash a report is cached and judged
  stale by.
  """

  alias Clay.{Assembly, Hardware, Project, Scene, Settings}
  alias Clay.Hardware.Holes
  alias Clay.Scene.{Joint, Math, Object}

  @fixed ~w(glue screw press snap magnet thread)
  @gripping ~w(tap pilot thread insert trap slot press glue captive)
  @limits %{
    "contact_mm3" => 0.5,
    "free_mm" => 5,
    "step_mm" => 0.25,
    "loose_mm" => 0.5,
    "press_play_mm" => 0.1,
    "glue_area_mm2" => 20,
    "push_n" => 40,
    "hold_n" => 2,
    "line_width_mm" => 0.4
  }

  @doc "Whether a part is a test print, which the check leaves out."
  @spec test_print?(Object.t()) :: boolean()
  def test_print?(%Object{} = o), do: match?(%{"test" => true}, Map.get(o, :print))

  @doc "The objects the check sees: printed parts, hardware, context, and fixtures named by a joint."
  @spec bodies(Project.t(), Scene.t()) :: [Object.t()]
  def bodies(%Project{} = project, %Scene{} = scene) do
    Enum.filter(participants(scene), &File.regular?(Assembly.stl_path(project, &1.id)))
  end

  @doc "All mechanical participants, including those whose geometry is missing. Spares are print counts, not bodies."
  @spec participants(Scene.t()) :: [Object.t()]
  def participants(%Scene{} = scene) do
    jointed = MapSet.new(Enum.flat_map(scene.joints, &[&1["a"], &1["b"]]))

    for %Object{role: role} = o <- scene.objects,
        role in ~w(part hardware context) or (role == "fixture" and o.id in jointed),
        not test_print?(o),
        do: o
  end

  @doc """
  The spec map and the joints' failures the Elixir side already knows
  (screw joints whose fasteners fail). `fasteners` is `Clay.Hardware.check/1`'s
  result.
  """
  @spec build(Project.t(), Scene.t(), Scene.anchors(), keyword(), map()) :: map()
  def build(%Project{} = project, %Scene{} = scene, anchors, opts, fasteners) do
    exact? = Keyword.get(opts, :exact, false)
    bodies = if exact?, do: participants(scene), else: bodies(project, scene)
    ids = MapSet.new(bodies, & &1.id)
    objects = Map.new(scene.objects, &{&1.id, &1})
    broken = Scene.broken(scene)

    joints =
      for j <- scene.joints,
          not List.keymember?(broken, j["id"], 0),
          j["a"] in ids and (j["b"] in ids or flexure?(j)) do
        j
        |> Joint.resolve(objects)
        |> world(scene, anchors, objects)
        |> press_play(project, objects)
      end

    {unverified, joint_issues} = unverified(joints, fasteners)

    %{
      "name" => project.slug,
      "bodies" =>
        Enum.map(bodies, fn o ->
          b = body(project, scene, anchors, o)
          if exact?, do: Map.put(b, "accuracy", "exact"), else: b
        end),
      "links" => links(bodies, joints, unverified, objects),
      "ground" => ground(bodies),
      "joints" => joints,
      "frames" => frames(scene, anchors, bodies),
      "unverified" => unverified,
      "fasteners" => fasteners["fasteners"] || [],
      "issues" => (fasteners["issues"] || []) ++ joint_issues ++ broken_issues(broken, scene),
      "materials" => materials(),
      "fits" => fits(project, bodies),
      "limits" => @limits,
      "sequence" => Keyword.get(opts, :sequence, true),
      "probe" => opts[:objects]
    }
  end

  defp body(project, scene, anchors, %Object{} = o) do
    copies = Scene.instance_matrices(scene, o.id, anchors, 0)

    %{
      "id" => o.id,
      "role" => o.role,
      "stl" => Assembly.stl_path(project, o.id),
      "copies" => copies,
      "print_up" => if(o.role == "part", do: print_up(o)),
      "mass_g" => mass(o, length(copies)),
      "material" => material(o),
      "item" => item(o),
      "length" => if(o.role == "hardware", do: Hardware.length_mm(o.source))
    }
  end

  defp print_up(o), do: Holes.print_up(o)

  defp flexure?(j), do: j["type"] == "flexure" and is_nil(j["b"])

  # The print tolerance each material in use prints to: the measured fit when
  # the user printed the coupon, else the defaults (docs/COMPLIANCE.md 4.7).
  defp fits(project, bodies) do
    for %Object{role: "part"} = o <- bodies, into: %{} do
      m = material(o)
      {m, Map.take(Settings.fit(project, nil, m), ~w(slop slip source))}
    end
  end

  defp material(%Object{} = o), do: (Map.get(o, :print) || %{})["material"] || "pla"

  defp mass(%Object{role: "hardware", source: source}, copies) do
    item = Hardware.item(source["item"]) || %{}
    length = Hardware.length_mm(source) || 0

    each =
      cond do
        is_number(item["mass_g"]) -> item["mass_g"]
        is_number(item["mass_g_per_mm"]) -> item["mass_g_per_mm"] * length
        true -> 0
      end

    each * copies
  end

  defp mass(_o, _copies), do: nil

  defp item(%Object{role: "hardware", source: source} = o) do
    item = Hardware.item(source["item"]) || %{}

    %{
      "id" => item["id"],
      "kind" => item["kind"],
      "tool" => item["tool"],
      "dims" => item["dims"] || %{},
      "values" => Hardware.params(source),
      "grips" => grips(o)
    }
  end

  defp item(_o), do: nil

  defp grips(%Object{} = o) do
    for {part, feature} <- Map.get(o, :holes) || %{}, feature in @gripping, do: part
  end

  # Fixed joints that hold, hardware gripped by a part, and hardware pinned on hardware.
  defp links(bodies, joints, unverified, objects) do
    # A joint that holds also holds its own hardware: the wood screws in a fence grip nothing printed.
    by_joint =
      for j <- joints,
          j["type"] in @fixed,
          j["id"] not in unverified,
          other <- [j["b"] | j["hardware"] || []] do
        %{"a" => j["a"], "b" => other, "joint" => j["id"]}
      end

    ids = MapSet.new(bodies, & &1.id)

    by_hardware =
      for %Object{role: "hardware"} = o <- bodies,
          other <- grips(o) ++ hardware_parent(o, objects),
          other in ids do
        %{"a" => o.id, "b" => other, "joint" => nil}
      end

    by_joint ++ by_hardware
  end

  defp hardware_parent(%Object{parent: p}, objects) do
    case objects[p] do
      %Object{role: "hardware"} -> [p]
      _ -> []
    end
  end

  defp ground(bodies) do
    case for(o <- bodies, o.role == "context", do: o.id) do
      [] ->
        case Enum.find(bodies, &(&1.role == "part" and is_nil(&1.parent))) ||
               Enum.find(bodies, &(&1.role == "part")) do
          nil -> []
          o -> [o.id]
        end

      context ->
        context
    end
  end

  # Axes and points given in an object's own frame, also in the world, as the CLI needs them.
  defp world(j, scene, anchors, objects) do
    a = Scene.world_matrix(scene, j["a"], anchors, 0)

    j
    |> put_some("axis_w", j["axis"] && rotate(a, j["axis"]))
    |> put_some("origin_w", j["origin"] && Math.transform_point(a, j["origin"]))
    |> Map.update("flex", nil, &flex_world(&1, scene, anchors, objects))
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  # A press joint whose parts have a measured fit (docs/PLUGINS.md 4.11) may
  # play up to that fit's press gap plus 0.05 mm, the looser part's. Without
  # one it keeps the shared limit, press_play_mm.
  defp press_play(%{"type" => "press"} = j, project, objects) do
    case measured_press([j["a"], j["b"]], project, objects) do
      [] -> j
      gaps -> Map.put(j, "press_play_mm", Float.round(Enum.max(gaps) + 0.05, 4))
    end
  end

  defp press_play(j, _project, _objects), do: j

  defp measured_press(ids, project, objects) do
    for id <- ids,
        %Object{role: "part"} = o <- [objects[id]],
        %{"source" => "measured", "press" => press} <- [Settings.fit(project, nil, material(o))],
        do: press * 1.0
  end

  defp flex_world(nil, _scene, _anchors, _objects), do: nil

  defp flex_world(%{} = f, scene, anchors, objects) do
    case objects[f["body"]] do
      %Object{} = body ->
        m = Scene.world_matrix(scene, body.id, anchors, 0)

        f
        |> Map.put_new("material", material(body))
        |> put_some("axis_w", f["axis"] && rotate(m, f["axis"]))
        |> put_some("bend_w", f["bend"] && rotate(m, f["bend"]))

      nil ->
        f
    end
  end

  # A direction in an object's own frame, in the world.
  defp rotate([a, b, c, _, d, e, f, _, g, h, i | _], [x, y, z]),
    do: [a * x + b * y + c * z, d * x + e * y + f * z, g * x + h * y + i * z]

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp frames(scene, anchors, bodies) do
    for %Object{role: "part"} = o <- bodies, Scene.moving?(scene, o.id), into: %{} do
      times = Scene.sample_times(scene, o.id, 24)

      {o.id,
       %{
         "times" => times,
         "matrices" => Enum.map(times, &Scene.world_matrix(scene, o.id, anchors, &1))
       }}
    end
  end

  # A screw joint is trusted only when its fasteners pass and reach both of its pieces.
  defp unverified(joints, fasteners) do
    failing =
      for %{"severity" => "error", "objects" => objs} <- fasteners["issues"] || [],
          o <- objs,
          into: MapSet.new(),
          do: o

    touched =
      Enum.reduce(fasteners["fasteners"] || [], %{}, fn f, acc ->
        parts = for p <- f["parts"] || [], (p["material_mm"] || []) != [], do: p["id"]
        Map.update(acc, f["id"], MapSet.new(parts), &MapSet.union(&1, MapSet.new(parts)))
      end)

    for %{"type" => "screw"} = j <- joints, reduce: {[], []} do
      {ids, issues} ->
        hw = j["hardware"] || []
        bad = Enum.filter(hw, &MapSet.member?(failing, &1))

        reached =
          hw
          |> Enum.map(&Map.get(touched, &1, MapSet.new()))
          |> Enum.reduce(MapSet.new(), &MapSet.union/2)

        missing =
          if MapSet.size(reached) > 0,
            do: Enum.reject([j["a"], j["b"]], &MapSet.member?(reached, &1)),
            else: []

        cond do
          bad != [] ->
            {[j["id"] | ids],
             [
               issue(
                 j,
                 "the fastener check fails for #{Enum.join(bad, ", ")}, so the screws don't hold #{j["a"]} yet.",
                 "Fix the fastener errors above."
               )
               | issues
             ]}

          missing != [] ->
            {[j["id"] | ids],
             [
               issue(
                 j,
                 "its screws never reach #{Enum.join(missing, " or ")}, so they can't hold it.",
                 "Move the hardware or the holes so the screws pass through both pieces."
               )
               | issues
             ]}

          true ->
            {ids, issues}
        end
    end
    |> then(fn {ids, issues} -> {Enum.reverse(ids), Enum.reverse(issues)} end)
  end

  # Joints that loaded but break a rule (Clay.Scene.broken/1): the check
  # leaves them out and says so, so the agent repairs them with `joint`.
  defp broken_issues(broken, scene) do
    for {id, msg} <- broken, j = Enum.find(scene.joints, &(&1["id"] == id)) do
      %{
        "code" => "invalid_joint",
        "severity" => "error",
        "objects" => Enum.reject([j["a"], j["b"]], &is_nil/1),
        "joint" => id,
        "state" => nil,
        "message" => "#{String.trim_trailing(msg, ".")}. The check left #{id} out.",
        "fix" =>
          "Replace #{id} with joints that pass, using the `joint` tool (remove it, then add them).",
        "where" => nil,
        "direction" => nil,
        "moved" => nil,
        "image" => nil
      }
    end
  end

  defp issue(j, text, fix) do
    %{
      "code" => "joint_unverified",
      "severity" => "error",
      "objects" => [j["a"], j["b"]],
      "joint" => j["id"],
      "state" => nil,
      "message" => "#{j["a"]}: the screw joint #{j["id"]} isn't verified: #{text}",
      "fix" => fix,
      "where" => nil,
      "direction" => nil,
      "moved" => nil,
      "image" => nil
    }
  end

  defp materials, do: Hardware.materials()

  @doc """
  What a check's result depends on: the scene, the anchors, every body's STL,
  the hardware catalog, measured fits, the check's own code and the
  options. A report whose hash differs from this is stale.

  A volume counts without its name and colour, so a carve added or moved
  without a render stales the report, and renaming one doesn't.
  """
  @spec input_hash(Project.t(), Scene.t(), Scene.anchors(), keyword()) :: String.t()
  def input_hash(%Project{} = project, %Scene{} = scene, anchors, opts) do
    stls =
      for o <- if(opts[:exact], do: participants(scene), else: bodies(project, scene)) do
        {o.id, file_hash(Assembly.stl_path(project, o.id))}
      end

    py = Application.fetch_env!(:clay, :py_project)

    code =
      for f <- Path.wildcard(Path.join(py, "src/clay_py/mechanics*.py")) |> Enum.sort(),
          do: file_hash(f)

    catalog = file_hash(Application.app_dir(:clay, "priv/hardware/index.json"))

    fits =
      {scene.objects
       |> Enum.map(& &1.id)
       |> measured_press(project, Map.new(scene.objects, &{&1.id, &1})),
       fits(project, bodies(project, scene))}

    objects =
      Enum.map(scene.objects, fn
        %Object{role: "volume"} = v -> %{v | name: nil, color: nil}
        o -> o
      end)

    {Scene.to_map(%{scene | objects: objects, joints: Enum.sort_by(scene.joints, & &1["id"])}),
     anchors, stls, code, catalog, fits, normalize(opts)}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc "The options that change a check's result, in one canonical form."
  @spec normalize(keyword()) :: map()
  def normalize(opts) do
    normalized = %{
      "sequence" => Keyword.get(opts, :sequence, true) != false,
      "objects" => opts[:objects] && Enum.sort(opts[:objects])
    }

    if opts[:exact], do: Map.put(normalized, "accuracy", "exact"), else: normalized
  end

  defp file_hash(path) do
    case File.read(path) do
      {:ok, bin} -> :crypto.hash(:sha256, bin)
      _ -> nil
    end
  end
end
