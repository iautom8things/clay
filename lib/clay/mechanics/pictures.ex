defmodule Clay.Mechanics.Pictures do
  @moduledoc """
  Pictures for the mechanics check (docs/ASSEMBLY.md 3.6): one look per issue
  with its objects highlighted, a dot where it happens, the objects ghosted
  where the problem takes them and a red arrow along the move; an exploded
  overview of the assembly order; and a look at a joint with an arrow for its
  intended motion.
  """

  require Logger

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Scene.{Math, Object}

  @max_issues 6
  @red "#dc2626"
  @size [1000, 750]

  @doc "Draws up to #{@max_issues} issues, errors first, and fills each one's `image` (project-relative)."
  @spec issues(Project.t(), Scene.t(), [map()]) :: [map()]
  def issues(%Project{} = project, %Scene{} = scene, issues) do
    anchors = Scene.cached_anchors(project)
    known = MapSet.new(scene.objects, & &1.id)
    dir = Project.path(project, "out/mechanics")

    drawn =
      issues
      |> Enum.with_index(1)
      |> Enum.filter(fn {i, _} -> Enum.any?(i["objects"] || [], &(&1 in known)) end)
      |> Enum.take(@max_issues)
      |> Task.async_stream(
        fn {issue, n} -> {n, draw(project, scene, anchors, issue, n, dir, known)} end,
        max_concurrency: 3,
        timeout: to_timeout(minute: 3),
        on_timeout: :kill_task
      )
      |> Enum.flat_map(fn
        {:ok, {n, {:ok, path}}} -> [{n, Path.relative_to(path, project.dir)}]
        _ -> []
      end)
      |> Map.new()

    issues
    |> Enum.with_index(1)
    |> Enum.map(fn {i, n} -> Map.put(i, "image", drawn[n]) end)
  end

  defp draw(project, scene, anchors, issue, n, dir, known) do
    ids = Enum.filter(issue["objects"] || [], &(&1 in known))

    markers =
      if is_list(issue["where"]),
        do: [%{"at" => issue["where"], "label" => "#{n}", "color" => "#111827"}],
        else: []

    extra = ghosts(project, scene, anchors, issue["moved"]) ++ arrow(issue["arrow"])

    Assembly.look(project,
      highlight: ids,
      hide: Enum.filter(issue["hidden"] || [], &(&1 in known)),
      markers: markers,
      extra: extra,
      views: [
        %{"title" => "#{n}. #{issue["code"]}", "azimuth" => -60, "elevation" => 30, "fit" => ids}
      ],
      size: @size,
      out: Path.join(dir, "issue_#{n}.png")
    )
  rescue
    e ->
      Logger.warning("mechanics picture #{n}: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp ghosts(project, scene, anchors, %{"objects" => objs, "delta" => [_ | _] = delta}) do
    for id <- objs,
        Scene.get(scene, id),
        stl = Assembly.stl_path(project, id),
        File.regular?(stl) do
      %{
        "id" => "#{id}_moved",
        "label" => "#{id}, moved",
        "stl" => stl,
        "matrix" => Math.multiply(delta, Scene.world_matrix(scene, id, anchors, 0)),
        "color" => @red,
        "alpha" => 0.35,
        "highlight" => false
      }
    end
  end

  defp ghosts(_project, _scene, _anchors, _moved), do: []

  defp arrow(path) when is_binary(path) do
    if File.regular?(path),
      do: [
        %{
          "id" => "arrow",
          "label" => "the move",
          "stl" => path,
          "matrix" => Math.identity(),
          "color" => @red,
          "alpha" => 1.0,
          "highlight" => true
        }
      ],
      else: []
  end

  defp arrow(_), do: []

  @doc """
  The assembly order, exploded: each step's pieces drawn back along the way
  they come in (up to 40 % of the scene's size), numbered by step.
  """
  @spec overview(Project.t(), Scene.t(), map(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def overview(
        %Project{} = project,
        %Scene{} = scene,
        %{"sequence" => %{"steps" => [_ | _] = steps}} = report,
        out
      ) do
    anchors = Scene.cached_anchors(project)
    reach = 0.4 * scene_size(project)
    together = report["copies_stl"] || %{}

    {extra, markers} =
      steps
      |> Enum.flat_map(fn s -> Enum.map(s["objects"], &{&1, s}) end)
      # a connector put in on the bench rides in again with its part: draw it once, at its own step
      |> Enum.uniq_by(fn {id, _s} -> id end)
      |> Enum.flat_map(fn {id, s} ->
        placed(project, scene, anchors, id, s, reach, together[id])
      end)
      |> Enum.unzip()

    markers = markers |> Enum.uniq_by(& &1["label"])

    Assembly.look(project,
      hide: for(o <- scene.objects, o.role != "context", do: o.id),
      extra: extra,
      markers: markers,
      views: [%{"title" => "Assembly order", "azimuth" => -60, "elevation" => 30, "fit" => "all"}],
      size: @size,
      out: out
    )
  end

  def overview(_project, _scene, _report, _out), do: {:error, "no assembly sequence"}

  # The object drawn back along the way it comes in. Hardware with copies is drawn from the
  # check's one-mesh file of all its copies (already in the world), so it is one legend entry.
  defp placed(project, scene, anchors, id, step, reach, together) do
    with %Object{} = o <- Scene.get(scene, id),
         stl = Assembly.stl_path(project, id),
         true <- File.regular?(stl) do
      shift = translation(offset(step, reach))
      world = Math.multiply(shift, Scene.world_matrix(scene, id, anchors, 0))

      {file, matrix} =
        if together && File.regular?(together), do: {together, shift}, else: {stl, world}

      [
        {%{
           "id" => "#{id}_step",
           "label" => "#{step["n"]}. #{o.name || id}",
           "stl" => file,
           "matrix" => matrix,
           "color" => Object.shown_color(%{o | color: o.color || Object.default_color(o.role)}),
           "alpha" => 1.0,
           "highlight" => false
         },
         %{
           "at" => Math.transform_point(world, center(project, id)),
           "label" => "#{step["n"]}",
           "color" => "#111827"
         }}
      ]
    else
      _ -> []
    end
  end

  defp offset(%{"direction" => [x, y, z]} = s, reach) do
    d = min(s["distance_mm"] || 0, reach)
    [-x * d, -y * d, -z * d]
  end

  defp offset(_, _), do: [0, 0, 0]

  defp translation([x, y, z]), do: [1, 0, 0, x, 0, 1, 0, y, 0, 0, 1, z, 0, 0, 0, 1]

  defp center(project, id) do
    case manifest_bbox(project, id) do
      %{"min" => [a, b, c], "max" => [d, e, f]} -> [(a + d) / 2, (b + e) / 2, (c + f) / 2]
      _ -> [0, 0, 0]
    end
  end

  defp manifest_bbox(project, id) do
    with %{"objects" => objects} <- Assembly.manifest(project),
         %{"bbox" => bbox} <- Enum.find(objects, &(&1["id"] == id)),
         do: bbox,
         else: (_ -> nil)
  end

  defp scene_size(project) do
    case Assembly.manifest(project) do
      %{"objects" => objects} ->
        objects
        |> Enum.filter(&(&1["role"] in ~w(part hardware)))
        |> Enum.map(fn o -> o["bbox"]["size"] |> Enum.max(fn -> 0 end) end)
        |> Enum.max(fn -> 100 end)

      _ ->
        100
    end
  end

  @doc """
  A look at joint `j`: its two objects solid, the rest ghosted, and a red
  arrow along its intended motion when it moves (resolved axis in the world).
  """
  @spec joint(Project.t(), Scene.t(), map(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def joint(%Project{} = project, %Scene{} = scene, j, out) do
    anchors = Scene.cached_anchors(project)

    extra =
      with %{"axis" => [_, _, _] = axis, "type" => t} when t in ~w(slide spring hinge) <- j,
           %Object{} <- Scene.get(scene, j["a"]) do
        m = Scene.world_matrix(scene, j["a"], anchors, 0)
        dir = unit(rotate(m, axis))
        reach = extent(project, j["a"], m, dir)
        from = Math.transform_point(m, center(project, j["a"])) |> add(scale(dir, reach + 5))
        path = Path.join(Path.dirname(out), "joint_#{j["id"]}_arrow.stl")
        :ok = write_arrow(path, from, dir, max(40, reach))
        arrow(path)
      else
        _ -> []
      end

    Assembly.look(project,
      highlight: Enum.filter([j["a"], j["b"]], &Scene.get(scene, &1)),
      extra: extra,
      views: [
        %{"title" => j["id"], "azimuth" => -60, "elevation" => 30, "fit" => [j["a"], j["b"]]}
      ],
      size: @size,
      out: out
    )
  end

  # How far an object reaches from its centre along a world direction.
  defp extent(project, id, m, dir) do
    case manifest_bbox(project, id) do
      %{"min" => lo, "max" => hi} ->
        c = Math.transform_point(m, center(project, id))

        for x <- [Enum.at(lo, 0), Enum.at(hi, 0)],
            y <- [Enum.at(lo, 1), Enum.at(hi, 1)],
            z <- [Enum.at(lo, 2), Enum.at(hi, 2)] do
          p = Math.transform_point(m, [x, y, z])
          dot(Enum.zip_with(p, c, &(&1 - &2)), dir)
        end
        |> Enum.max()

      _ ->
        20
    end
  end

  defp add(a, b), do: Enum.zip_with(a, b, &(&1 + &2))
  defp scale(v, k), do: Enum.map(v, &(&1 * k))
  defp dot(a, b), do: a |> Enum.zip_with(b, &(&1 * &2)) |> Enum.sum()

  defp rotate([a, b, c, _, d, e, f, _, g, h, i | _], [x, y, z]),
    do: [a * x + b * y + c * z, d * x + e * y + f * z, g * x + h * y + i * z]

  @doc "Writes an ASCII STL arrow from `from` along `dir`, `length` mm long."
  @spec write_arrow(Path.t(), [number()], [number()], number()) :: :ok
  def write_arrow(path, from, dir, length) do
    [dx, dy, dz] = unit(dir)
    {u, v} = basis([dx, dy, dz])
    shaft = length * 0.7
    sides = 12

    ring = fn r, along ->
      for k <- 0..(sides - 1),
          do: point(from, [dx, dy, dz], u, v, r, along, 2 * :math.pi() * k / sides)
    end

    r = max(1.2, length / 30)
    base = ring.(r, 0)
    neck = ring.(r, shaft)
    head = ring.(r * 2.8, shaft)
    tip = point(from, [dx, dy, dz], u, v, 0, length, 0)
    start = point(from, [dx, dy, dz], u, v, 0, 0, 0)

    tris =
      for k <- 0..(sides - 1), k1 = rem(k + 1, sides), reduce: [] do
        acc ->
          acc ++
            [
              {start, Enum.at(base, k1), Enum.at(base, k)},
              {Enum.at(base, k), Enum.at(base, k1), Enum.at(neck, k1)},
              {Enum.at(base, k), Enum.at(neck, k1), Enum.at(neck, k)},
              {Enum.at(neck, k), Enum.at(neck, k1), Enum.at(head, k1)},
              {Enum.at(neck, k), Enum.at(head, k1), Enum.at(head, k)},
              {Enum.at(head, k), Enum.at(head, k1), tip}
            ]
      end

    body =
      Enum.map_join(tris, "", fn {a, b, c} ->
        "facet normal 0 0 0\n outer loop\n" <>
          Enum.map_join([a, b, c], "", fn [x, y, z] -> "  vertex #{x} #{y} #{z}\n" end) <>
          " endloop\nendfacet\n"
      end)

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "solid arrow\n" <> body <> "endsolid arrow\n")
  end

  defp point([fx, fy, fz], [dx, dy, dz], [ux, uy, uz], [vx, vy, vz], r, along, angle) do
    c = r * :math.cos(angle)
    s = r * :math.sin(angle)

    [
      fx + dx * along + ux * c + vx * s,
      fy + dy * along + uy * c + vy * s,
      fz + dz * along + uz * c + vz * s
    ]
  end

  defp unit([x, y, z]) do
    n = max(:math.sqrt(x * x + y * y + z * z), 1.0e-12)
    [x / n, y / n, z / n]
  end

  defp basis([x, _y, _z] = d) do
    helper = if abs(x) < 0.9, do: [1, 0, 0], else: [0, 1, 0]
    u = unit(cross(helper, d))
    {u, cross(d, u)}
  end

  defp cross([a, b, c], [d, e, f]), do: [b * f - c * e, c * d - a * f, a * e - b * d]
end
