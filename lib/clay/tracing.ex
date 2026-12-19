defmodule Clay.Tracing do
  @moduledoc """
  Exact outlines from one photo of tools on the Clay mat (docs/TRACING.md).

  `run/3` traces a project photo with `clay-py trace` into
  `.clay/traces/<time>/`, `add_objects/4` adds picked outlines to the scene
  as `outline` fixtures, and `mat_path/1` serves the printable mat.
  """

  alias Clay.{Cli, Project, Projects, Scene}

  @papers ~w(letter a4)
  @keep 20
  @timeout to_timeout(minute: 5)
  @thickness 10
  @clearance 0.5
  # How far up a tool's near sides (facing the point under the lens) and far sides are seen,
  # as shares of its thickness, by its `sides`. The same as clay_py.trace.SIDES; the study
  # behind them is in docs/TRACING.md, "Taking parallax out".
  @sides %{"straight" => {1 / 3, 2 / 3}, "round" => {1 / 2, 1 / 2}, "uneven" => {1 / 2, 0}}

  @doc """
  Traces `photo`, a project-relative image, with `clay-py trace`. Options:
  `paper` (`"auto"`, `"letter"` or `"a4"`), `min_area` (mm²), and `on_event`,
  called with each progress event.

  Returns `{:ok, %{outlines:, preview:, rectified:, objects:, warnings:, paper:, marker_rms_mm:, camera:}}`,
  where `outlines`, `preview` and `rectified` are project-relative paths,
  `objects` are the traced objects from outlines.json and `camera` its
  camera estimate (`parallax_mm/3` takes it). A photo whose markers can't be
  found is `{:error, msg}`, and `msg` says how to retake it.
  """
  def run(%Project{} = project, photo, opts \\ []) do
    with {:ok, image} <- photo_path(project, photo) do
      dir = Project.path(project, "traces/#{System.os_time(:millisecond)}")
      File.mkdir_p!(dir)

      args =
        [
          "trace",
          "--image",
          image,
          "--out-dir",
          dir,
          "--paper",
          to_string(opts[:paper] || "auto")
        ] ++
          if(opts[:min_area], do: ["--min-area", to_string(opts[:min_area])], else: [])

      case Cli.py(args, timeout: @timeout, on_event: opts[:on_event]) do
        {:ok, done} ->
          prune(project)
          result(project, dir, done)

        {:error, msg} ->
          File.rm_rf(dir)
          {:error, msg}
      end
    end
  end

  @doc """
  Checks that `photo`, a project-relative image, shows the Clay mat flat enough
  to measure on, with `clay-py mat-check`. Returns `{:ok, %{"paper" =>,
  "marker_rms_mm" =>, "markers" =>, "missing" =>}}`, or `{:error, msg}` saying
  how to retake it.
  """
  def check_mat(%Project{} = project, photo) do
    with {:ok, image} <- photo_path(project, photo),
         {:ok, done} <- Cli.py(["mat-check", "--image", image], timeout: @timeout) do
      {:ok, Map.take(done, ~w(paper marker_rms_mm markers missing))}
    end
  end

  defp photo_path(project, photo) do
    with true <- is_binary(photo),
         {:ok, path} <- Projects.safe_path(project, photo),
         true <- File.regular?(path) do
      {:ok, path}
    else
      _ -> {:error, "no photo #{inspect(photo)} in the project"}
    end
  end

  defp result(project, dir, done) do
    rel = &(&1 && Path.relative_to(Path.expand(&1, dir), project.dir))
    outlines = rel.(done["outlines"] || "outlines.json")

    with {:ok, traced} <- load(project, outlines) do
      {:ok,
       %{
         outlines: outlines,
         preview: rel.(done["preview"]),
         rectified: rel.(done["rectified"]),
         objects: traced["objects"],
         warnings: done["warnings"] || [],
         paper: done["paper"],
         marker_rms_mm: done["marker_rms_mm"],
         camera: traced["camera"]
       }}
    end
  end

  @doc "outlines.json of the newest trace, project-relative, or `nil` before the first."
  def latest(%Project{} = project) do
    project
    |> traces()
    |> Enum.map(&Path.join(&1, "outlines.json"))
    |> Enum.find(&File.regular?/1)
    |> then(&(&1 && Path.relative_to(&1, project.dir)))
  end

  @doc """
  Adds traced objects as fixtures and returns `{:ok, objects}`. It doesn't
  render. `outlines` is outlines.json from `run/3` (project-relative or
  absolute), and `picks` are

      [%{"id" => "t1", "name" => "Chisel", "thickness" => 22, "sides" => "uneven"}]

  `name` defaults to "Tool 1" for `t1`, and `thickness` (mm, how tall the tool
  lies) to 10. A pick may also give `sides`, which takes the parallax of that
  thickness back out of the outline (`parallax_scale/1`): `"straight"` for a
  tool that thick all along with flat faces (a case, a block, pliers),
  `"round"` for one round across (a pen, a hex key), or `"uneven"` for a thick
  round handle on a thin blade or shaft (a chisel, a screwdriver). Without it
  the outline stays as traced, as a flat tool's should. Each object gets an id
  from its name (`chisel`, `chisel_2`), an `outline` source with the trace's
  camera, and a transform to its centroid, so the tools keep the layout they
  had on the mat. Options:

    * `parent`, `anchor`: pin every object there, such as a shadow board's
      pocket anchor; otherwise they're roots
    * `clearance`: default 0.5
    * `motion`: `%{"path" => [...]}`; default none, since a flat tool lifts
      straight out
  """
  def add_objects(%Project{} = project, outlines, picks, opts \\ []) do
    opts = Map.new(opts, fn {k, v} -> {to_string(k), v} end)

    with {:ok, traced} <- load(project, outlines),
         {:ok, scene} <- Scene.read(project),
         {:ok, attrs} <- fixtures(scene, traced, picks, opts) do
      Scene.add_objects(project, attrs)
    end
  end

  defp load(_project, nil),
    do: {:error, "nothing is traced yet: trace a photo of the Clay mat first"}

  defp load(project, outlines) when is_binary(outlines) do
    with {:ok, path} <- Projects.safe_path(project, outlines),
         {:ok, json} <- File.read(path),
         {:ok, %{"objects" => objects} = traced} when is_list(objects) <- Jason.decode(json) do
      {:ok, traced}
    else
      _ -> {:error, "can't read traced outlines from #{outlines}"}
    end
  end

  defp fixtures(_scene, _traced, [], _opts), do: {:error, "pick at least one traced object"}

  defp fixtures(scene, traced, picks, opts) when is_list(picks) do
    by_id = Map.new(traced["objects"], &{&1["id"], &1})
    taken = MapSet.new(scene.objects, & &1.id)

    picks
    |> Enum.reduce_while({:ok, [], taken}, fn pick, {:ok, acc, taken} ->
      pick = Map.new(pick, fn {k, v} -> {to_string(k), v} end)

      with {:ok, t} <- traced_object(by_id, pick["id"]),
           {:ok, thickness} <- thickness(pick),
           {:ok, sides} <- sides(pick) do
        name = name(pick, t)
        id = unique_id(slug(name), taken)
        fixture = fixture(id, name, t, thickness, sides, traced["camera"], opts)
        {:cont, {:ok, [fixture | acc], MapSet.put(taken, id)}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, attrs, _taken} -> {:ok, Enum.reverse(attrs)}
      error -> error
    end
  end

  defp fixtures(_scene, _traced, _picks, _opts),
    do: {:error, ~s(picks must be a list like [%{"id" => "t1", "name" => "Chisel"}])}

  defp traced_object(by_id, id) do
    case by_id do
      %{^id => t} ->
        {:ok, t}

      _ ->
        {:error,
         "no traced object #{inspect(id)} (traced: #{by_id |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"}
    end
  end

  defp thickness(pick) do
    case pick["thickness"] do
      nil -> {:ok, @thickness}
      "" -> {:ok, @thickness}
      t when is_number(t) and t > 0 -> {:ok, t}
      t when is_binary(t) -> t |> Float.parse() |> positive(pick)
      _ -> positive(:error, pick)
    end
  end

  defp positive({t, ""}, _pick) when t > 0, do: {:ok, t}

  defp positive(_, pick),
    do: {:error, "thickness of #{pick["id"]} must be a number of mm above 0"}

  defp sides(pick) do
    case pick["sides"] do
      none when none in [nil, "", "none"] -> {:ok, nil}
      sides when is_map_key(@sides, sides) -> {:ok, sides}
      _ -> {:error, "sides of #{pick["id"]} must be straight, round or uneven, or left out"}
    end
  end

  defp name(pick, t) do
    case String.trim(to_string(pick["name"])) do
      "" -> "Tool " <> String.trim_leading(to_string(t["id"]), "t")
      name -> name
    end
  end

  defp slug(name) do
    name
    |> String.normalize(:nfd)
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
    |> case do
      "" -> "tool"
      slug -> slug
    end
  end

  defp unique_id(base, taken) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}_#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp fixture(id, name, t, thickness, sides, camera, opts) do
    [cx, cy] = t["centroid"]
    holes = t["holes"] || []

    source =
      %{"type" => "outline", "points" => microns(t["points"]), "thickness" => thickness}
      |> put_some("holes", if(holes != [], do: Enum.map(holes, &microns/1)))
      |> put_some("camera", source_camera(camera, cx, cy))
      |> put_some("sides", sides)

    %{
      "id" => id,
      "name" => name,
      "role" => "fixture",
      "source" => source,
      "parent" => opts["parent"],
      "anchor" => opts["anchor"],
      "transform" => %{"translate" => [mm(cx), mm(cy), 0], "rotate" => [0, 0, 0]},
      "clearance" => opts["clearance"] || @clearance,
      "motion" => opts["motion"]
    }
  end

  # The trace's camera in the outline's own frame, whose origin is its centroid.
  defp source_camera(%{"height_mm" => h, "nadir" => [nx, ny]}, cx, cy)
       when is_number(h) and h > 0 and is_number(nx) and is_number(ny),
       do: %{"height" => h, "nadir" => [mm(nx - cx), mm(ny - cy)]}

  defp source_camera(_camera, _cx, _cy), do: nil

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  # Traced points are good to 0.15 mm; microns keep scene.json short.
  defp microns(points), do: for([x, y] <- points, do: [mm(x), mm(y)])
  defp mm(v), do: Float.round(v * 1.0, 3)

  ## Parallax

  @doc """
  How far parallax pushes a traced tool's far side outward when it lies
  `thickness` mm tall, in mm: the reach r from the point under the lens to
  its farthest outline point, times `thickness / (height - thickness)`.
  `camera` and `object` are from outlines.json (the `camera` of `run/3`).
  nil without a camera estimate.
  """
  def parallax_mm(
        %{"height_mm" => h, "nadir" => [nx, ny]},
        %{"points" => points} = object,
        thickness
      )
      when is_number(h) and is_number(thickness) and thickness > 0 and h > thickness do
    [cx, cy] = object["centroid"] || [0, 0]
    reach(points, [nx - cx, ny - cy]) * thickness / (h - thickness)
  end

  def parallax_mm(_camera, _object, _thickness), do: nil

  @doc """
  The parallax correction of an `outline` source, as `{near, far, nadir}`: how
  much to scale its near sides (facing the point under the lens) and its far
  sides about `nadir`, in its own frame. A point z mm up traces scaled by
  h / (h - z) about the point under the lens, h the camera's height, so scaling
  by (h - z) / h, never under 0.5, puts it back. Each side's z is its share of
  the thickness by `sides`:

  | `sides` | near | far |
  |---|---|---|
  | `"straight"` | 1/3 | 2/3 |
  | `"round"` | 1/2 | 1/2 |
  | `"uneven"` | 1/2 | 0 |

  The outline renders as the intersection of its two scaled copies when
  `near > far`, as the one copy when they're equal, and as their union when
  `near < far`: an uneven tool's round handle hides the paper under its near
  side, which comes back out, while its far side stays as traced so the
  correction never cuts into its blade. nil without `camera` and `sides`: a
  flat tool stays as traced.
  """
  def parallax_scale(%{"camera" => %{"height" => h, "nadir" => nadir}, "sides" => sides} = source)
      when is_map_key(@sides, sides) do
    thickness = source["thickness"] || @thickness
    {near, far} = @sides[sides]
    {scale_back(h, near * thickness), scale_back(h, far * thickness), nadir}
  end

  def parallax_scale(_source), do: nil

  defp scale_back(h, z), do: max(0.5, (h - z) / h)

  @doc """
  For an `outline` source with a camera: `%{grow: mm, taken: mm}`, how far
  parallax pushed its far side out at its thickness and how much of that
  `parallax_scale/1` takes back off it (0 without `sides`, and for `"uneven"`,
  which leaves its far side as traced). nil without a camera.
  """
  def parallax(%{"camera" => %{"height" => h, "nadir" => nadir}, "points" => points} = source) do
    thickness = source["thickness"] || @thickness
    r = reach(points, nadir)

    taken =
      case parallax_scale(source) do
        {_near, far, _nadir} -> r * (1 - far)
        nil -> 0.0
      end

    if h > thickness, do: %{grow: r * thickness / (h - thickness), taken: taken}
  end

  def parallax(_source), do: nil

  defp reach(points, [nx, ny]) do
    points
    |> Enum.map(fn [x, y] -> :math.sqrt((x - nx) ** 2 + (y - ny) ** 2) end)
    |> Enum.max(fn -> 0.0 end)
  end

  defp traces(project) do
    project
    |> Project.path("traces/*")
    |> Path.wildcard()
    |> Enum.filter(&match?({_, ""}, Integer.parse(Path.basename(&1))))
    |> Enum.sort_by(&String.to_integer(Path.basename(&1)), :desc)
  end

  defp prune(project), do: project |> traces() |> Enum.drop(@keep) |> Enum.each(&File.rm_rf/1)

  ## The mat

  @doc """
  `{:ok, url}` of the printable mat PDF for `paper` (`"letter"` or `"a4"`),
  served from `priv/static/mat/`, or `{:error, msg}`. `clay-py mat` makes it
  once, and again when mat.py changes. Its preview is beside it as `.png`.
  """
  def mat_path(paper) when paper in @papers do
    name = "clay-mat-#{paper}"
    pdf = Path.join(mat_dir(), name <> ".pdf")

    if current?(pdf) do
      {:ok, "/mat/#{name}.pdf"}
    else
      File.mkdir_p!(mat_dir())
      tmp = "#{Path.rootname(pdf)}.#{System.unique_integer([:positive])}.tmp"

      case Cli.py(["mat", "--out", tmp <> ".pdf", "--paper", paper], timeout: @timeout) do
        {:ok, done} ->
          if preview = done["preview"], do: File.rename(preview, Path.rootname(pdf) <> ".png")
          File.rename!(done["output"] || tmp <> ".pdf", pdf)
          {:ok, "/mat/#{name}.pdf"}

        {:error, msg} ->
          File.rm(tmp <> ".pdf")
          File.rm(tmp <> ".png")
          {:error, "can't make the mat: #{msg}"}
      end
    end
  end

  def mat_path(paper), do: {:error, "paper must be letter or a4, not #{inspect(paper)}"}

  # Tests point `:mat_dir` at stand-ins (config/test.exs), so no mount runs clay-py.
  defp mat_dir,
    do: Application.get_env(:clay, :mat_dir, Application.app_dir(:clay, "priv/static/mat"))

  defp current?(pdf) do
    code = Path.join(Application.fetch_env!(:clay, :py_project), "src/clay_py/mat.py")

    case {File.stat(pdf, time: :posix), File.stat(code, time: :posix)} do
      {{:ok, %{mtime: made}}, {:ok, %{mtime: changed}}} -> made >= changed
      {{:ok, _}, _} -> true
      _ -> false
    end
  end
end
