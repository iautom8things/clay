defmodule Clay.Laser.Export do
  @moduledoc """
  Laser files for the xTool P3 (docs/LASER.md 5): every laser part laid flat
  on sheets of its material, the cut paths offset for the kerf, as SVG that
  xTool Studio imports at size, one file per sheet and one per part, plus
  each sheet's picture, `settings.md` (which colour is which operation, and
  the settings for each material) and `report.json`, in
  `<project>/export/laser/`.

  The nesting and the SVG are `clay-py laser-export`; each part's
  cuttability check (`Clay.Laser.check/2`) runs first and its findings go in
  the report.
  """

  alias Clay.{Assembly, Cli, Jobs, Laser, Project, Scene}

  @version 1
  @timeout to_timeout(minute: 5)
  @py_files ~w(laser.py)

  @type report :: map()

  @doc "`<project>/export/laser`."
  def dir(%Project{dir: dir}), do: Path.join(dir, "export/laser")

  @doc """
  Renders, checks every laser part and writes the export. Options:

    * `objects`: laser part ids (default: every laser part)
    * `sheet`: `[w, h]` mm, the stock every part is nested on (default: each
      material's first stock size, `laser_materials`)
    * `on_progress`: `fn stage, fraction -> ... end`

  `{:ok, report}` (`report.json` plus `"stale" => false`) or `{:error, msg}`.
  """
  @spec run(Project.t(), keyword()) :: {:ok, report()} | {:error, String.t()}
  def run(%Project{} = project, opts \\ []) do
    progress = opts[:on_progress] || fn _, _ -> :ok end
    progress.("rendering parts", 0.0)

    with {:ok, sheet} <- sheet_size(opts[:sheet]),
         {:ok, _} <- render(project),
         {:ok, scene} <- Scene.read(project),
         {:ok, parts} <- parts(scene, opts[:objects]) do
      progress.("checking each part", 0.1)
      checks = checks(project, parts)
      out = dir(project)
      File.mkdir_p!(out)
      spec_path = Path.join(out, ".spec.#{System.unique_integer([:positive])}.json")
      machine = Laser.machine()

      File.write!(
        spec_path,
        Jason.encode!(%{
          "title" => project.title,
          "slug" => Project.stem(project),
          "machine" => Map.take(machine, ~w(id title bed)),
          "sheet" => sheet,
          "spacing" => 3,
          "margin" => 6,
          "parts" => Enum.map(parts, &part_spec(project, &1))
        })
      )

      result =
        Cli.py(["laser-export", "--spec", spec_path, "--out-dir", out],
          timeout: @timeout,
          on_event: fn
            %{"event" => "progress", "stage" => stage} = e ->
              progress.(stage, 0.2 + 0.8 * (e["fraction"] || 0))

            _ ->
              :ok
          end
        )

      File.rm(spec_path)

      with {:ok, done} <- result do
        report =
          done
          |> Map.drop(["event", "elapsed_s"])
          |> relative(project)
          |> Map.update("issues", [], &(&1 ++ check_issues(checks, parts)))
          |> Map.merge(%{
            "version" => @version,
            "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
            "input_hash" => input_hash(project, opts[:objects], sheet),
            "objects" => opts[:objects],
            "sheet" => sheet,
            "machine" => machine["title"],
            "materials" => materials(project, parts),
            "settings" => "export/laser/settings.md"
          })

        File.write!(Path.join(out, "settings.md"), settings_text(project, report))
        File.write!(report_path(project), Jason.encode_to_iodata!(report, pretty: true))
        {:ok, Map.put(report, "stale", false)}
      end
    end
  end

  defp sheet_size(nil), do: {:ok, nil}

  defp sheet_size([w, h]) when is_number(w) and is_number(h) and w > 0 and h > 0 do
    [bw, bh] = Laser.machine()["bed"]

    if (w <= bw and h <= bh) or (h <= bw and w <= bh),
      do: {:ok, [w, h]},
      else: {:error, "a #{w} x #{h} mm sheet doesn't fit the P3's #{bw} x #{bh} mm bed"}
  end

  defp sheet_size(_), do: {:error, "sheet is [width, height] in mm"}

  defp render(project) do
    case Assembly.render(project, views: false) do
      {:ok, result} ->
        {:ok, result}

      {:error, errors} ->
        {:error,
         "the parts don't render, so nothing was exported:\n" <>
           Enum.map_join(errors, "\n", fn {id, log} -> "#{id}: #{log}" end)}
    end
  end

  @doc "The laser parts to export: every one, or the listed ones (anything else is an error)."
  def parts(%Scene{} = scene, ids \\ nil) do
    parts = Laser.parts(scene)

    case ids do
      nil ->
        if parts == [],
          do:
            {:error,
             ~s(nothing to cut: no part is laser cut. Give a part laser: {"material": ...} \(laser_materials lists them\))},
          else: {:ok, parts}

      ids ->
        known = MapSet.new(parts, & &1.id)

        case Enum.reject(ids, &MapSet.member?(known, &1)) do
          [] -> {:ok, Enum.filter(parts, &(&1.id in ids))}
          bad -> {:error, "not laser parts of this scene: #{Enum.join(bad, ", ")}"}
        end
    end
  end

  defp checks(project, parts) do
    parts
    |> Task.async_stream(&{&1.id, Laser.check(project, &1.id)}, timeout: :infinity)
    |> Map.new(fn {:ok, result} -> result end)
  end

  # Each part's cuttability findings in the export's issue shape (docs/ASSEMBLY.md 1).
  defp check_issues(checks, parts) do
    for part <- parts, issue <- check_list(checks[part.id], part) do
      issue
    end
  end

  defp check_list({:ok, %{"issues" => issues}}, part) do
    for i <- issues do
      %{
        "code" => i["kind"],
        "severity" => i["severity"],
        "objects" => [part.id],
        "message" => "#{part.id}: #{i["detail"]}",
        "where" => i["where"]
      }
    end
  end

  defp check_list({:error, msg}, part),
    do: [
      %{
        "code" => "check_failed",
        "severity" => "warning",
        "objects" => [part.id],
        "message" => "#{part.id}: the cuttability check didn't run: #{msg}"
      }
    ]

  defp part_spec(project, part) do
    %{
      "id" => part.id,
      "name" => part.name,
      "layers" => Laser.layers_path(project, part.id),
      "material" => Laser.material_spec(project, part.laser["material"]),
      "sheet" => part.laser["sheet"],
      "test" => part.laser["test"] == true
    }
  end

  defp materials(project, parts) do
    for id <- parts |> Enum.map(& &1.laser["material"]) |> Enum.uniq() do
      Laser.material_spec(project, id)
      |> Map.take(~w(id title thickness kerf measured preset settings notes))
    end
  end

  # Paths as the project's /files route serves them.
  defp relative(report, project) do
    rel = fn path -> path && Path.relative_to(path, project.dir) end

    report
    |> Map.update("sheets", [], fn sheets ->
      Enum.map(sheets, fn s ->
        s |> Map.update("file", nil, rel) |> Map.update("image", nil, rel)
      end)
    end)
    |> Map.update("parts", [], fn parts -> Enum.map(parts, &Map.update(&1, "file", nil, rel)) end)
    |> Map.update("contact_sheet", nil, rel)
  end

  @doc "Starts an export job (kind `laser`), as `run/2` with progress. Returns the job id."
  def start(%Project{} = project, opts \\ []) do
    Jobs.start(Project.key(project), "laser", fn update ->
      progress = fn stage, fraction -> update.(stage: stage, fraction: fraction) end

      case run(project, Keyword.put(opts, :on_progress, progress)) do
        {:ok, report} -> {:ok, summary(report)}
        error -> error
      end
    end)
  end

  @doc "`\"2 sheets of 3 mm basswood plywood, about 6 min of laser time\"`."
  def summary(report) do
    n = length(report["sheets"] || [])

    titles =
      report["materials"] |> List.wrap() |> Enum.map(&short_title(&1["title"])) |> Enum.uniq()

    [
      "#{n} #{if n == 1, do: "sheet", else: "sheets"}#{if titles != [], do: " of " <> Enum.join(titles, " and ")}",
      report["total_time_s"] && "about #{duration(report["total_time_s"])} of laser time"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  @doc """
  A material's title as `{name, thickness}`: `"Basswood plywood, 3 mm"` is
  `{"basswood plywood", "3 mm"}`, `"Slate (engrave only)"` `{"slate (engrave only)", nil}`.
  """
  def split_title(title) when is_binary(title) do
    case String.split(title, ", ", parts: 2) do
      [name, thickness] -> {String.downcase(name), thickness}
      [name] -> {String.downcase(name), nil}
    end
  end

  @doc "`\"3 mm basswood plywood\"`: a title with no comma, for a line of facts."
  def short_title(title) when is_binary(title) do
    case split_title(title) do
      {name, nil} -> name
      {name, thickness} -> "#{thickness} #{name}"
    end
  end

  def short_title(_), do: "material"

  @doc "`\"45 s\"`, `\"6 min\"` or `\"1 h 05 min\"`."
  def duration(seconds) when is_number(seconds) and seconds < 60,
    do: "#{max(round(seconds), 1)} s"

  def duration(seconds) when is_number(seconds), do: Clay.Export.duration(max(seconds, 60))

  @doc """
  The last export's report with `"stale"`: true when a laser part, the scene,
  the user's measured sheets, the catalog or the exporter changed since. Nil
  when there is none.
  """
  def last(%Project{} = project) do
    with {:ok, body} <- File.read(report_path(project)),
         {:ok, %{"input_hash" => hash} = report} <- Jason.decode(body) do
      Map.put(report, "stale", hash != input_hash(project, report["objects"], report["sheet"]))
    else
      _ -> nil
    end
  end

  defp report_path(project), do: Path.join(dir(project), "report.json")

  @doc "What an export depends on. Same hash, same files."
  def input_hash(%Project{} = project, objects \\ nil, sheet \\ nil) do
    scene = Scene.load(project)
    parts = Laser.parts(scene)
    py = Path.join(Application.fetch_env!(:clay, :py_project), "src/clay_py")

    [
      file_hash(Scene.path(project), true),
      Enum.map(parts, &{&1.id, file_hash(Laser.layers_path(project, &1.id))}),
      Enum.map(parts, &Laser.sheet(project, &1.laser["material"])),
      Enum.map(@py_files, &file_hash(Path.join(py, &1))),
      file_hash(Application.app_dir(:clay, "priv/laser/materials.json")),
      objects,
      sheet
    ]
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp file_hash(path, scene? \\ false) do
    case File.read(path) do
      {:ok, body} -> :crypto.hash(:sha256, if(scene?, do: Scene.hash_input(body), else: body))
      _ -> nil
    end
  end

  @doc """
  `settings.md`: how to take the sheets into xTool Studio. Studio makes one
  layer per colour but doesn't know which operation each is, so this says,
  with the settings to start from for each material, and what to leave alone
  (its own kerf offset and "Resize slots": Clay already did both).
  """
  def settings_text(project, report) do
    colors = report["colors"] || %{}
    sheets = report["sheets"] || []

    materials =
      for m <- report["materials"] || [] do
        s = m["settings"] || %{}

        rows =
          for {layer, label} <- [
                {"cut", "Cut"},
                {"score", "Score"},
                {"engrave", "Engrave (fill)"}
              ],
              s[layer] do
            v = s[layer]

            "| #{colors[layer] || "-"} #{color_name(layer)} | #{label} | #{v["power"]} % | #{v["speed"]} mm/s | " <>
              if(layer == "engrave",
                do: "#{v["lines_per_cm"] || 100} lines/cm |",
                else: "#{v["passes"] || 1} |"
              )
          end

        """
        ### #{m["title"]}

        #{if m["measured"], do: "Your sheet: #{m["thickness"]} mm thick, kerf #{m["kerf"]} mm (measured).", else: "Nominal #{m["thickness"]} mm, kerf #{m["kerf"]} mm: measure your sheet and cut the kerf coupon to tighten the joints."}
        Studio material: #{m["preset"] || "none"}.

        | colour | layer | power | speed | passes or density |
        |---|---|---|---|---|
        #{Enum.join(rows, "\n")}

        #{s["source"]}. #{m["notes"]}
        """
      end

    sheet_lines =
      for s <- sheets do
        parts = Enum.map_join(s["parts"], ", ", &(&1["name"] || &1["id"]))

        "#{s["n"]}. #{s["name"]}: #{s["material_title"]}, #{fmt(s["size_mm"])} mm, #{s["file"]}. " <>
          "#{parts}. About #{duration(s["time_s"])}."
      end

    """
    # #{project.title}: laser files for the xTool P3

    #{length(sheets)} #{if length(sheets) == 1, do: "sheet", else: "sheets"}, about #{duration(report["total_time_s"] || 0)} of laser time.

    ## In xTool Studio

    1. Import a sheet's SVG (File, then Import). It is sized in millimetres: check that
       it measures the sheet's size below. If it comes in smaller, set Import settings,
       SVG DPI, to 96, and "Imported image too large for the canvas" to "Keep its size".
    2. Studio makes one layer per colour, but doesn't know which is which. Set each
       layer's type: red #{colors["cut"]} to Cut, blue #{colors["score"]} to Score, black
       #{colors["engrave"]} to Engrave (fill). Then pick the material, or type the settings
       below.
    3. Leave Kerf offset at 0 and don't use Resize slots: Clay already moved every cut
       half the kerf out of the part, so parts come out the size they were drawn.
    4. Keep processing order on Auto: engraving, then scores, then cuts, holes before
       outlines. The file is in that order too.
    5. Lay the sheet in the bed's top left corner; the parts are placed from there. Use
       the honeycomb panel for small pieces: they fall between the standard slats.

    ## Settings to start from

    Starting points from published P3 numbers; run Studio's material test on a new
    sheet before a long job.

    #{Enum.join(materials, "\n")}
    ## Sheets

    #{Enum.join(sheet_lines, "\n")}
    """
  end

  defp color_name("cut"), do: "red"
  defp color_name("score"), do: "blue"
  defp color_name("engrave"), do: "black"

  defp fmt([w, h]), do: "#{num(w)} x #{num(h)}"
  defp num(v) when is_float(v) and v == trunc(v), do: trunc(v)
  defp num(v), do: v
end
