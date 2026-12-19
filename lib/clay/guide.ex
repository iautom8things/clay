defmodule Clay.Guide do
  @moduledoc """
  The assembly guide (docs/ASSEMBLY.md section 5): editable steps in
  `.clay/guide.json`, made from the mechanics check's assembly sequence;
  the viewer's guide mode payload; and the exports (a picture per step, a
  self-contained web page and a PDF) in the project's `export/` folder.
  """

  alias Clay.{Assembly, Chat, History, Project, Scene}
  alias Clay.Guide.{Context, Page, Pictures, Steps}

  @editable ~w(title notes tools camera)

  @type guide :: map()

  @doc "`.clay/guide.json`."
  def path(%Project{} = project), do: Project.path(project, "guide.json")

  @doc "The saved guide, or nil."
  @spec load(Project.t()) :: guide() | nil
  def load(%Project{} = project) do
    with {:ok, body} <- File.read(path(project)),
         {:ok, %{"steps" => steps} = guide} when is_list(steps) <- Jason.decode(body),
         do: guide,
         else: (_ -> nil)
  end

  @doc "The mechanics check's last report, or nil (`Clay.Mechanics.report/1`)."
  @spec report(Project.t()) :: map() | nil
  def report(%Project{} = project), do: Clay.Mechanics.report(project)

  @doc "True when the scene is an assembly the guide is for."
  @spec applies?(Scene.t()) :: boolean()
  def applies?(%Scene{} = scene), do: Clay.Mechanics.applies?(scene)

  @doc """
  True when `guide` wasn't made from `report` (the scene changed and the
  check ran again), or the report itself is stale.
  """
  @spec stale?(guide() | nil, map() | nil) :: boolean()
  def stale?(nil, _report), do: true
  def stale?(_guide, nil), do: false
  def stale?(guide, report), do: report["stale"] == true or guide["from"] != report["input_hash"]

  @doc """
  Makes the guide from the current mechanics report, running the check when
  there is none or it is stale, and saves it. Steps edited in the old guide
  keep their title, notes, tools and camera. `{:error, text}` when the parts
  can't be put together (the report's issue is the answer).

  Options: `check: false` never runs the check (uses the report as it is).
  """
  @spec generate(Project.t(), keyword()) :: {:ok, guide()} | {:error, String.t()}
  def generate(%Project{} = project, opts \\ []) do
    baseline = History.hold(project, "user", fn _save -> History.fingerprint(project) end)

    with {:ok, report} <- current_report(project, opts) do
      History.hold(project, "user", fn _save ->
        Scene.hold(project, fn _replace ->
          if History.fingerprint(project) == baseline do
            build(project, report)
          else
            {:error, "Main changed while making the guide. Try again."}
          end
        end)
      end)
    end
  end

  defp build(project, report) do
    with {:ok, scene} <- Scene.read(project),
         {:ok, steps} <- sequence(report) do
      ctx = Context.new(scene, Assembly.manifest(project), report)
      old = load(project)

      guide = %{
        "version" => 1,
        "title" => project.title || project.slug,
        "intro" => intro(old, project, ctx, steps),
        "intro_edited" => old != nil and old["intro_edited"] == true,
        "from" => report["input_hash"],
        "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        "steps" => steps |> Steps.build(ctx) |> keep_edits(old) |> number()
      }

      save(project, guide)
      {:ok, guide}
    end
  end

  defp current_report(project, opts) do
    report = report(project)

    cond do
      opts[:check] == false and report ->
        {:ok, report}

      report == nil or report["stale"] == true ->
        case Clay.Mechanics.check(project, sequence: true) do
          {:ok, report} -> {:ok, report}
          {:error, msg} -> {:error, "The assembly check failed: #{msg}"}
        end

      true ->
        {:ok, report}
    end
  end

  defp sequence(%{"sequence" => %{"ok" => true, "steps" => [_ | _] = steps}}), do: {:ok, steps}

  defp sequence(%{"sequence" => %{"ok" => false} = seq} = report) do
    stuck =
      (report["issues"] || [])
      |> Enum.filter(&(&1["code"] == "no_sequence"))
      |> Enum.map_join(" ", & &1["message"])

    stuck = if stuck == "", do: inspect(seq["stuck"]), else: stuck
    {:error, "The parts can't be put together in any order yet, so there is no guide. #{stuck}"}
  end

  defp sequence(_report),
    do:
      {:error, "The last assembly check has no sequence. Run check_assembly with sequence: true."}

  defp intro(%{"intro_edited" => true, "intro" => intro}, _project, _ctx, _seq), do: intro

  defp intro(_old, _project, ctx, _seq) do
    parts =
      Enum.count(ctx.objects, fn {id, o} -> o.role == "part" and Context.assembled?(ctx, id) end)

    pieces = ctx.hardware |> Map.values() |> Enum.map(& &1.count) |> Enum.sum()

    hw =
      case pieces do
        0 -> ""
        1 -> " and one piece of hardware"
        n -> " and #{n} pieces of hardware"
      end

    "#{parts} printed #{if parts == 1, do: "part", else: "parts"}#{hw}. Each step shows what goes where and which way it moves into place."
  end

  defp keep_edits(steps, nil), do: steps

  defp keep_edits(steps, old) do
    edited = for s <- old["steps"] || [], s["edited"] == true, into: %{}, do: {s["id"], s}

    Enum.map(steps, fn step ->
      case edited[step["id"]] do
        nil -> step
        e -> step |> Map.merge(Map.take(e, @editable)) |> Map.put("edited", true)
      end
    end)
  end

  defp number(steps),
    do: steps |> Enum.with_index(1) |> Enum.map(fn {s, n} -> Map.put(s, "n", n) end)

  @doc """
  Edits step `step` (its number, its id, or `"intro"`) with any of `title`,
  `notes`, `tools`, `camera`, and marks it edited so a new guide keeps it.
  Returns the guide and the step (nil for the intro).
  """
  @spec edit_step(Project.t(), integer() | String.t(), map()) ::
          {:ok, guide(), map() | nil} | {:error, String.t()}
  def edit_step(%Project{} = project, step, attrs) when is_map(attrs) do
    History.hold(project, "user", fn _save -> edit_step_locked(project, step, attrs) end)
  end

  defp edit_step_locked(project, step, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with %{} = guide <-
           load(project) || {:error, "There is no guide yet. Make one with `guide` first."},
         :ok <- validate_edit(attrs) do
      if step == "intro" do
        guide =
          Map.merge(guide, %{"intro" => attrs["notes"] || guide["intro"], "intro_edited" => true})

        save(project, guide)
        {:ok, guide, nil}
      else
        case find_step(guide, step) do
          nil ->
            {:error,
             "No step #{inspect(step)}: the guide has steps 1 to #{length(guide["steps"])}."}

          found ->
            edited = found |> Map.merge(Map.take(attrs, @editable)) |> Map.put("edited", true)
            steps = Enum.map(guide["steps"], &if(&1["id"] == found["id"], do: edited, else: &1))
            guide = Map.put(guide, "steps", steps)
            save(project, guide)
            {:ok, guide, edited}
        end
      end
    end
  end

  defp validate_edit(attrs) do
    cond do
      Map.has_key?(attrs, "title") and not (is_binary(attrs["title"]) and attrs["title"] != "") ->
        {:error, "title must be a non-empty string"}

      Map.has_key?(attrs, "notes") and not is_binary(attrs["notes"]) ->
        {:error, "notes must be a string"}

      Map.has_key?(attrs, "tools") and
          not (is_list(attrs["tools"]) and Enum.all?(attrs["tools"], &is_binary/1)) ->
        {:error, "tools must be a list of strings"}

      not camera?(attrs["camera"]) ->
        {:error, ~s|camera must be null or {"azimuth": deg, "elevation": deg, "zoom": n}|}

      true ->
        :ok
    end
  end

  defp camera?(nil), do: true

  defp camera?(%{} = c),
    do:
      Enum.all?(~w(azimuth elevation), &is_number(c[&1])) and
        (c["zoom"] == nil or is_number(c["zoom"]))

  defp camera?(_), do: false

  @doc "Step `step` of `guide`: by number (1-based) or by id."
  def find_step(guide, n) when is_integer(n), do: Enum.at(guide["steps"], n - 1)

  def find_step(guide, s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> find_step(guide, n)
      _ -> Enum.find(guide["steps"], &(&1["id"] == s))
    end
  end

  def find_step(_guide, _), do: nil

  defp save(project, guide) do
    write_json(path(project), guide)
    Chat.broadcast(Clay.Project.key(project), {:guide, guide})
    :ok
  end

  ## Jobs

  @doc "Runs the assembly check with its sequence, for the Assemble tab's Check now."
  @spec check(Project.t()) :: {:ok, String.t()} | {:error, String.t()}
  def check(%Project{} = project) do
    case Clay.Mechanics.check(project, sequence: true) do
      {:ok, report} -> {:ok, report["summary"] || "Checked."}
      {:error, msg} -> {:error, msg}
    end
  end

  @doc "Makes the guide and all its files, reporting stages to `update` (a `Clay.Jobs` job)."
  @spec make(Project.t(), (keyword() -> any())) :: {:ok, String.t()} | {:error, String.t()}
  def make(%Project{} = project, update \\ fn _ -> :ok end) do
    update.(stage: "making the steps")

    with {:ok, guide} <- generate(project),
         _ = update.(stage: "drawing #{length(guide["steps"]) + 1} pictures and the PDF"),
         {:ok, %{files: files}} <- export(project) do
      {:ok, "Guide ready: #{length(guide["steps"])} steps, #{length(files)} files in export/."}
    end
  end

  ## The Assemble tab

  @doc """
  What the Assemble tab shows: the mechanics report's state (`:works`,
  `:problems`, `:unchecked`), its error and warning issues, the guide and
  whether it is stale, the printed parts, the BOM and tools, and the
  exported files (project-relative paths, those that exist).
  """
  @spec status(Project.t()) :: map()
  def status(%Project{} = project) do
    report = report(project)
    guide = load(project)
    issues = for i <- (report || %{})["issues"] || [], i["severity"] in ~w(error warning), do: i

    state =
      cond do
        report == nil or report["stale"] == true -> :unchecked
        issues != [] or get_in(report, ["sequence", "ok"]) == false -> :problems
        true -> :works
      end

    scene =
      case Scene.read(project) do
        {:ok, scene} -> scene
        _ -> %Scene{}
      end

    bom = bom(project)
    stem = Project.stem(project)

    files =
      %{
        pdf: "export/#{stem}_assembly.pdf",
        html: "export/#{stem}_assembly.html",
        pictures:
          project.dir
          |> Path.join("export/guide/step_*.png")
          |> Path.wildcard()
          |> Enum.sort()
          |> Enum.map(&Path.relative_to(&1, project.dir))
      }
      |> Map.new(fn
        {k, path} when is_binary(path) ->
          {k, if(File.regular?(Path.join(project.dir, path)), do: path)}

        other ->
          other
      end)

    %{
      report: report,
      state: state,
      issues: issues,
      steps: get_in(report || %{}, ["sequence", "steps"]) |> List.wrap() |> length(),
      guide: guide,
      stale: guide != nil and stale?(guide, report),
      parts:
        for(
          o <- scene.objects,
          o.role == "part",
          get_in(Map.get(o, :print) || %{}, ["test"]) != true,
          do: %{id: o.id, name: o.name || o.id, color: o.color}
        ),
      bom: bom,
      tools:
        (Enum.map(bom, & &1["tool"]) ++
           Enum.flat_map((guide || %{})["steps"] || [], &(&1["tools"] || [])))
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Steps.distinct_tools(),
      files: files
    }
  end

  @doc "The BOM lines, or [] when the BOM can't be made."
  @spec bom(Project.t()) :: [map()]
  def bom(%Project{} = project) do
    case Clay.Hardware.bom(project) do
      {:ok, lines} -> lines
      _ -> []
    end
  end

  ## Viewer

  @doc """
  The `viewer:guide` payload for step `n` (1-based) of `guide`
  (docs/ASSEMBLY.md 5.2). Objects of the step just before sit at rest, older
  ones are ghosted, later ones are hidden; hardware prepared in an earlier
  step (inserts, captive magnets) rides in with its part.
  """
  @spec viewer_payload(guide(), pos_integer(), map() | nil) :: map()
  def viewer_payload(guide, n, _manifest \\ nil) do
    steps = guide["steps"]
    n = n |> max(1) |> min(length(steps))
    step = Enum.at(steps, n - 1)
    arrive = arrivals(steps)
    before = Enum.take(steps, n - 1)

    {shown, ghost} =
      case step["kind"] do
        "prepare" ->
          earlier =
            for s <- before,
                s["kind"] == "prepare",
                s["part"] == step["part"],
                id <- s["objects"],
                do: id

          {[step["part"] | earlier], []}

        "check" ->
          k = assembly_index(steps, n)
          {for({id, i} <- arrive, i <= k, do: id), []}

        _ ->
          k = assembly_index(steps, n)
          prev = for {id, i} <- arrive, i == k - 1, do: id
          older = for {id, i} <- arrive, i < k - 1, do: id
          {prev, older}
      end

    riders =
      if step["kind"] in ["prepare", "check"],
        do: [],
        else: riders(steps, step, n)

    current = Enum.map(step["moves"] || [], &current_move/1) ++ riders

    %{
      "on" => true,
      "step" => n,
      "total" => length(steps),
      "title" => step["title"],
      "kind" => step["kind"],
      "shown" => Enum.uniq(shown) -- Enum.map(current, & &1["id"]),
      "ghost" => Enum.uniq(ghost) -- Enum.map(current, & &1["id"]),
      "current" => current,
      "highlight" => Enum.map(step["hardware"] || [], & &1["object"]),
      "focus" => focus(step, shown),
      "context" => step["kind"] != "prepare",
      "motion" => step["motion"],
      "camera" => step["camera"]
    }
  end

  defp current_move(m) do
    %{
      "id" => m["object"],
      "direction" => m["direction"],
      "distance_mm" => m["distance_mm"] || 0,
      "then" => m["then"],
      "path" => m["path"] && %{"from_t" => m["path"]["from_t"]},
      "stage" => m["stage"] || 0,
      "with" => m["with"]
    }
  end

  # Inserts and captive magnets prepared earlier come in with their part.
  defp riders(steps, step, n) do
    moves = Map.new(step["moves"] || [], &{&1["object"], &1})

    for s <- Enum.take(steps, n - 1),
        s["kind"] == "prepare",
        move = moves[s["part"]],
        id <- s["objects"] do
      %{
        "id" => id,
        "direction" => nil,
        "distance_mm" => 0,
        "path" => nil,
        "stage" => move["stage"] || 0,
        "with" => s["part"]
      }
    end
  end

  # Index of each object's arrival among the assembly steps (not prepare, not
  # check). Prepared hardware arrives with its part.
  defp arrivals(steps) do
    assembly = steps |> Enum.reject(&(&1["kind"] in ["prepare", "check"])) |> Enum.with_index(1)
    own = for {s, i} <- assembly, id <- s["objects"], into: %{}, do: {id, i}

    prepared =
      for s <- steps,
          s["kind"] == "prepare",
          id <- s["objects"],
          i = own[s["part"]],
          into: %{},
          do: {id, i}

    Map.merge(prepared, own)
  end

  defp assembly_index(steps, n) do
    steps |> Enum.take(n) |> Enum.count(&(&1["kind"] not in ["prepare", "check"]))
  end

  defp focus(step, shown) do
    case step["kind"] do
      "prepare" -> [step["part"] | step["objects"]]
      "check" -> step["objects"]
      _ -> Enum.uniq(step["objects"] ++ Enum.filter(step["targets"] || [], &(&1 in shown)))
    end
  end

  ## Exports

  @formats ~w(png html pdf)

  @doc """
  Writes the guide's files into `export/` (docs/ASSEMBLY.md 5.3), making the
  guide first when there is none. `formats` is any of `png`, `html`, `pdf`
  (html and pdf need the pictures, so they make them too).

  Returns `{:ok, %{files: [project-relative paths], pages: n | nil, preview: png | nil}}`,
  where `preview` is the PDF's first page as a PNG.
  """
  @spec export(Project.t(), [String.t()]) :: {:ok, map()} | {:error, String.t()}
  def export(%Project{} = project, formats \\ @formats) do
    formats = Enum.map(formats, &to_string/1)

    with :ok <- known_formats(formats),
         {:ok, guide} <- ensure(project),
         {:ok, scene} <- Scene.read(project),
         {:ok, pics} <- Pictures.render(project, guide, scene) do
      out = Path.join(project.dir, "export")
      pngs = Pictures.publish(pics, Path.join(out, "guide"))

      html_out = Path.join(out, "#{Project.stem(project)}_assembly.html")
      pdf_out = Path.join(out, "#{Project.stem(project)}_assembly.pdf")

      with {:ok, html} <-
             maybe(formats, ["html", "pdf"], fn ->
               Page.html(project, guide, scene, pics, html_out)
             end),
           {:ok, pdf} <- maybe(formats, ["pdf"], fn -> Page.pdf(html, pdf_out) end) do
        Chat.broadcast(Clay.Project.key(project), {:guide, guide})
        if "html" not in formats and html, do: File.rm(html)
        preview = pdf && Page.first_page(pdf, Project.path(project, "out/guide/pdf_page1.png"))

        files =
          if("png" in formats, do: pngs, else: []) ++
            Enum.filter([html_out, pdf], &(&1 && File.exists?(&1)))

        files = if "html" in formats, do: files, else: files -- [html_out]

        {:ok,
         %{
           files: Enum.map(Enum.uniq(files), &Path.relative_to(&1, project.dir)),
           pages: pdf && Page.page_count(pdf),
           preview: preview,
           stale: guide["stale"] == true
         }}
      end
    end
  end

  defp known_formats(formats) do
    case formats -- @formats do
      [] -> :ok
      bad -> {:error, "Unknown formats #{Enum.join(bad, ", ")}; use png, html and pdf."}
    end
  end

  defp maybe(formats, wanted, fun) do
    if Enum.any?(wanted, &(&1 in formats)), do: fun.(), else: {:ok, nil}
  end

  @doc """
  The saved guide when it is current, else a new one. When making a new one
  fails but there is a saved guide, the saved one, marked `"stale"`.
  """
  @spec ensure(Project.t()) :: {:ok, guide()} | {:error, String.t()}
  def ensure(%Project{} = project) do
    guide = load(project)

    cond do
      guide && not stale?(guide, report(project)) ->
        {:ok, guide}

      true ->
        case generate(project) do
          {:ok, guide} -> {:ok, guide}
          {:error, _} when guide != nil -> {:ok, Map.put(guide, "stale", true)}
          error -> error
        end
    end
  end

  @doc """
  The step pictures for `guide` (rendered or from cache), as
  `[{step_n, png}]` with step 0 the exploded overview.
  """
  defdelegate pictures(project, guide, scene), to: Pictures, as: :render

  @doc """
  The step's hardware as chip labels, copies of the same item and length
  added up: two rows of "4 × M3 insert" are "8 × M3 insert".
  """
  @spec chips(map()) :: [String.t()]
  def chips(step) do
    (step["hardware"] || [])
    |> Enum.group_by(&{&1["item"] || &1["object"], &1["length"]})
    |> Enum.sort_by(fn {_, [first | _]} -> Enum.find_index(step["hardware"], &(&1 == first)) end)
    |> Enum.map(fn {_, [first | _] = rows} ->
      count = rows |> Enum.map(&(&1["count"] || 1)) |> Enum.sum()

      Regex.replace(~r/^\d+ × /u, first["label"] || first["object"], "")
      |> then(&"#{count} × #{&1}")
    end)
  end

  @doc "One step as a line of text, as the MCP tools return it."
  @spec line(map()) :: String.t()
  def line(step) do
    hw = chips(step)
    objects = "[" <> Enum.join(step["objects"] || [], ", ") <> "]"

    [
      "#{step["n"]}. #{step["title"]}.",
      objects,
      if(hw != [], do: "Hardware: #{Enum.join(hw, ", ")}."),
      if(step["tools"] not in [nil, []], do: "Tools: #{Enum.join(step["tools"], ", ")}."),
      if(step["notes"] not in [nil, ""], do: "Notes: #{step["notes"]}"),
      if(step["edited"], do: "(edited)")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  ## Helpers

  @doc false
  def read_json(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = map} <- Jason.decode(body),
         do: map,
         else: (_ -> nil)
  end

  defp write_json(path, map) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode_to_iodata!(map, pretty: true))
    File.rename!(tmp, path)
  end
end
