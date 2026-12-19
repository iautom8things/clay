defmodule Clay.Laser do
  @moduledoc """
  Laser-cut parts for the xTool P3 (docs/LASER.md). A part with a `laser`
  field is drawn in 2D on three layers (`clay_cut()`, `clay_engrave()`,
  `clay_score()`), cut from a sheet of a catalog material
  (`priv/laser/materials.json`), and shown in the scene as that sheet
  extruded to its thickness.

  This module holds the catalog, the user's measured sheet of each material
  (thickness, kerf and slot fits, in `Clay.Settings`), the render of a part's
  layers (`render/4`, called by `Clay.Assembly`) and the cuttability check.
  The SVG export is `Clay.Laser.Export`.
  """

  alias Clay.{Cli, Project, Scad, Scene, Settings}
  alias Clay.Scene.Object

  @catalog "priv/laser/materials.json"
  @layers ~w(cut engrave score)
  @fit_keys ~w(press slip free)
  @timeout to_timeout(minute: 2)

  ## The catalog

  @doc "`priv/laser/materials.json`: `machine`, `materials` and `forbidden`, by id."
  def catalog do
    path = Application.app_dir(:clay, @catalog)
    mtime = File.stat(path, time: :posix) |> then(&if(elem(&1, 0) == :ok, do: elem(&1, 1).mtime))

    case :persistent_term.get(__MODULE__, nil) do
      {^mtime, catalog} ->
        catalog

      _ ->
        catalog =
          with {:ok, json} <- File.read(path),
               {:ok, %{"materials" => %{}} = catalog} <- Jason.decode(json) do
            catalog
          else
            _ -> %{"machine" => %{}, "materials" => %{}, "forbidden" => %{}}
          end

        :persistent_term.put(__MODULE__, {mtime, catalog})
        catalog
    end
  end

  @doc "The laser: the xTool P3, with its bed size."
  def machine, do: catalog()["machine"]

  @doc "The materials Clay cuts, by id."
  def materials, do: catalog()["materials"]

  @doc "Material `id` with its `id` in it, or nil."
  def material(id) when is_binary(id) do
    case materials()[id] do
      nil -> nil
      m -> Map.put(m, "id", id)
    end
  end

  def material(_), do: nil

  @doc "Materials that must never go in the laser, by id: `title` and `why`."
  def forbidden, do: catalog()["forbidden"]

  @doc "Why `laser.material` can't be `id`, or nil when it can."
  def material_error(id) when is_binary(id) do
    cond do
      materials()[id] ->
        nil

      bad = forbidden()[id] ->
        "#{bad["title"]} must never be laser cut: #{bad["why"]}"

      true ->
        "laser.material must be one of #{materials() |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"
    end
  end

  def material_error(_), do: "laser.material must be a material id from laser_materials"

  @doc "The layers a laser part draws, in the order the laser runs them."
  def layers, do: @layers

  @doc "Whether `object` is a laser-cut part."
  def part?(%Object{role: "part", laser: %{}}), do: true
  def part?(_), do: false

  @doc "The scene's laser parts."
  def parts(%Scene{objects: objects}), do: Enum.filter(objects, &part?/1)

  ## The user's sheet of a material

  @doc """
  The sheet of material `id` as the user has it: `thickness` and `kerf` in
  mm, and `press`, `slip` and `free`, mm added to `thickness` for a slot that
  takes the sheet. `source` is "measured" when the user recorded any of them
  (`put_sheet/3`), else "default" (the catalog's nominal thickness, typical
  kerf and fits). Nil for an unknown material.
  """
  def sheet(scope, id) do
    case material(id) do
      nil ->
        nil

      m ->
        defaults =
          %{"thickness" => m["thickness"], "kerf" => m["kerf"]}
          |> Map.merge(m["fit"] || %{"press" => 0.0, "slip" => 0.1, "free" => 0.25})

        case Settings.laser(scope, id) do
          %{} = saved ->
            defaults
            |> Map.merge(Map.take(saved, Map.keys(defaults) ++ ~w(note measured_at)))
            |> Map.put("source", "measured")

          nil ->
            Map.put(defaults, "source", "default")
        end
    end
  end

  @doc """
  Records what the user measured of material `id`: `thickness` (calipers on
  the sheet), `kerf`, or the readings of the kerf coupon, which give it:
  `length` (the coupon's 100 mm strip as cut) and `cut_kerf` (the kerf it was
  cut with, default the current one); `press`, `slip` and `free` (offsets
  from the thickness, from its slot comb); and a `note`. Returns the sheet as
  `sheet/2` will.
  """
  def put_sheet(scope, id, values) when is_map(values) do
    values = Map.new(values, fn {k, v} -> {to_string(k), v} end)

    with :ok <- Settings.proposal_measurements(scope),
         %{} = m <- material(id) || {:error, material_error(id)},
         :ok <-
           if(m["cut"] == false,
             do: {:error, "#{m["title"]} isn't cut, so it has no kerf or fit"},
             else: :ok
           ),
         {:ok, values} <- coupon_kerf(scope, id, values),
         :ok <- sheet_errors(m, values) do
      Settings.put_laser(scope, id, Map.take(values, ~w(thickness kerf note) ++ @fit_keys))
      {:ok, sheet(scope, id)}
    end
  end

  # The coupon's strip is drawn 100 mm long and cut with the kerf of the time:
  # it comes out 100 + cut_kerf - true_kerf long.
  defp coupon_kerf(scope, id, %{"length" => length} = values) when is_number(length) do
    cut_kerf = values["cut_kerf"] || sheet(scope, id)["kerf"]
    kerf = Float.round(cut_kerf + 100 - length, 3)
    {:ok, values |> Map.drop(~w(length cut_kerf)) |> Map.put("kerf", kerf)}
  end

  defp coupon_kerf(_scope, _id, %{"length" => _}),
    do: {:error, "length is the coupon strip's measured length in mm"}

  defp coupon_kerf(_scope, _id, values), do: {:ok, Map.delete(values, "cut_kerf")}

  defp sheet_errors(m, values) do
    nominal = m["thickness"]

    errors =
      for {k, v} <- values do
        case k do
          "thickness" ->
            unless is_number(v) and v >= nominal * 0.6 and v <= nominal * 1.4,
              do:
                "thickness must be the sheet measured with calipers, within 40% of its nominal #{nominal} mm"

          "kerf" ->
            unless is_number(v) and v >= 0 and v <= 0.6,
              do: "kerf must be between 0 and 0.6 mm (the P3 cuts 0.1 to 0.3 mm)"

          k when k in @fit_keys ->
            unless is_number(v) and v >= -0.5 and v <= 1,
              do: "#{k} must be mm added to the thickness, between -0.5 and 1"

          "note" ->
            unless is_binary(v) or is_nil(v), do: "note must be text"

          other ->
            "#{other} isn't a sheet value (thickness, kerf, length, cut_kerf, press, slip, free, note)"
        end
      end

    case Enum.reject(errors, &is_nil/1) do
      [] -> :ok
      errors -> {:error, Enum.join(errors, "; ")}
    end
  end

  @doc """
  The `_clay_laser` row of a part that reads `clay_sheet()` or `clay_slot()`:
  `[[id, [thickness, press, slip, free]]]`.
  """
  def rows(scope, %Object{id: id, laser: %{"material" => material}}) do
    case sheet(scope, material) do
      nil -> []
      s -> [[id, [s["thickness"] | Enum.map(@fit_keys, &s[&1])]]]
    end
  end

  def rows(_scope, _object), do: []

  @doc "What a laser part's render depends on besides its source: its sheet and this code."
  def identity(scope, %Object{laser: %{"material" => material}}) do
    {:laser, material, sheet(scope, material)["thickness"], code()}
  end

  def identity(_scope, _object), do: nil

  defp code do
    py = Application.fetch_env!(:clay, :py_project)

    with {:ok, text} <- File.read(Path.join(py, "src/clay_py/laser.py")),
         do: :crypto.hash(:sha256, text),
         else: (_ -> nil)
  end

  ## Render

  @doc """
  The burn beside a laser part's STL: `<id>.marks.stl`, a film on the floor
  of its engraving and scores, which the viewer and `look` draw in the
  material's `engrave_color`. Absent when it marks nothing.
  """
  def marks_path(stl), do: Path.rootname(stl) <> ".marks.stl"

  @doc "Where a laser part's layers go: `.clay/out/objects/<id>.laser.json`."
  def layers_path(%Project{} = project, id),
    do: Project.path(project, "out/objects/#{id}.laser.json")

  @doc """
  Renders a laser part: each layer exported from OpenSCAD as 2D SVG (with
  `-D clay_layer="cut"` and so on, all at once), then `clay-py laser-part`,
  which writes the flat part to `stl` (the cut region extruded to the sheet's
  `thickness`, engraving and scores shown as shallow marks on top) and its
  layers to `laser.json` beside it. A layer the file never calls is empty; a
  shape outside every layer (`clay_layer="none"` draws something) is an
  error, as is a layer holding 3D geometry. Returns what `Clay.Scad.render_file/3`
  does.
  """
  def render(file, stl, defines, thickness) do
    dir = Path.join(Path.dirname(stl), ".laser.#{System.unique_integer([:positive])}.tmp")
    File.mkdir_p!(dir)

    try do
      runs =
        (@layers ++ ["none"])
        |> Task.async_stream(
          fn layer ->
            out = Path.join(dir, "#{layer}.svg")
            {layer, Scad.render_2d(file, out, defines: Map.put(defines, "clay_layer", layer))}
          end,
          timeout: :infinity
        )
        |> Map.new(fn {:ok, {layer, result}} -> {layer, result} end)

      with {:ok, layers, out} <- layer_files(runs),
           spec = Path.join(dir, "spec.json"),
           :ok <-
             File.write(
               spec,
               Jason.encode!(%{
                 "layers" => layers,
                 "thickness" => thickness,
                 "stl" => stl,
                 "json" => Path.rootname(stl) <> ".laser.json",
                 "marks" => marks_path(stl)
               })
             ),
           {:ok, done} <- Cli.py(["laser-part", "--spec", spec], timeout: @timeout) do
        {:ok,
         %{
           stl: stl,
           stats: %{"laser" => done["stats"]},
           echo: Enum.reject(out.echo, &String.starts_with?(&1, "ECHO: clay_laser_layer")),
           warnings: out.warnings ++ (done["warnings"] || [])
         }}
      end
    after
      Clay.SafePath.rm_rf(dir)
    end
  end

  # The cut run evaluates every layer module, so its echo says which layers
  # the file uses. A used layer that exports nothing holds 3D shapes.
  defp layer_files(runs) do
    used =
      runs
      |> Map.values()
      |> Enum.flat_map(fn
        {:ok, %{echo: echo}} -> echo
        {:error, {:empty, echo}} -> echo
        _ -> []
      end)
      |> Enum.flat_map(&Regex.scan(~r/^ECHO: clay_laser_layer = "(\w+)"/, &1))
      |> MapSet.new(fn [_, layer] -> layer end)

    # Every run echoes the same anchors and uses; the first layer that drew anything carries them.
    main = Enum.find_value(@layers, &(match?({:ok, _}, runs[&1]) && elem(runs[&1], 1)))

    cond do
      match?({:ok, _}, runs["none"]) ->
        {:error,
         "it draws shapes outside clay_cut(), clay_engrave() and clay_score(): put every shape on a layer"}

      error = Enum.find_value(@layers, &hard_error(runs[&1])) ->
        {:error, error}

      bad = Enum.find(@layers, &(&1 in used and not match?({:ok, _}, runs[&1]))) ->
        {:error,
         "clay_#{bad}() holds no 2D shapes: a laser part draws in 2D (square, circle, polygon, text, " <>
           "or projection() of something 3D)"}

      is_nil(main) ->
        {:error,
         "it draws nothing: put the part's outline in clay_cut(), and marks in clay_engrave() or clay_score()"}

      true ->
        layers =
          for l <- @layers,
              into: %{},
              do: {l, with({:ok, r} <- runs[l], do: r.svg, else: (_ -> nil))}

        {:ok, layers, main}
    end
  end

  defp hard_error({:error, msg}) when is_binary(msg), do: msg
  defp hard_error(_), do: nil

  ## Cuttability

  @doc """
  What would stop part `id` cutting or engraving well on the P3: thin walls
  and bridges, narrow gaps, small holes, pieces that drop out of a hole or
  between the bed's slats, engraving too fine to show or off the part, a part
  too big for the bed, a material that can't be cut. Renders first when the
  part has no layers yet. `{:ok, report}`, the shape `Clay.Assembly.printability/2`
  returns (`summary`, `issues`, `image`, `stats`) plus `laser: true`.
  """
  def check(%Project{} = project, id) do
    with {:ok, scene} <- Scene.read(project),
         {:ok, part} <- laser_part(scene, id),
         {:ok, layers} <- rendered_layers(project, part.id),
         :ok <- Clay.Assembly.inside(project) do
      dir = Project.path(project, "out/laser")
      File.mkdir_p!(dir)
      spec = Path.join(dir, ".check.#{System.unique_integer([:positive])}.json")

      File.write!(
        spec,
        Jason.encode!(%{
          "part" => part.id,
          "name" => part.name,
          "layers" => layers,
          "material" => material_spec(project, part.laser["material"]),
          "bed" => machine()["bed"]
        })
      )

      result = Cli.py(["laser-check", "--spec", spec, "--out-dir", dir], timeout: @timeout)
      File.rm(spec)

      with {:ok, done} <- result do
        {:ok, done |> Map.drop(["event", "elapsed_s"]) |> Map.put("laser", true)}
      end
    end
  end

  @doc "A material as the Python side takes it: the catalog entry with the user's sheet in it."
  def material_spec(scope, id) do
    sheet = sheet(scope, id)

    material(id)
    |> Map.merge(Map.take(sheet, ~w(thickness kerf)))
    |> Map.put("measured", sheet["source"] == "measured")
  end

  defp laser_part(scene, id) do
    case Scene.get(scene, id) do
      nil -> {:error, "no object #{id}"}
      %Object{} = o -> if part?(o), do: {:ok, o}, else: {:error, "#{id} isn't a laser part"}
    end
  end

  defp rendered_layers(project, id) do
    path = layers_path(project, id)
    unless File.regular?(path), do: Clay.Assembly.render(project, views: false)
    if File.regular?(path), do: {:ok, path}, else: {:error, "#{id} doesn't render"}
  end
end
