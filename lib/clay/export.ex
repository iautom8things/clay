defmodule Clay.Export do
  @moduledoc """
  Print files for a Bambu Lab X1C or A1 mini
  (docs/ASSEMBLY.md section 4): a 3MF with one plate per large part or a
  packed plate of small ones, each part in its print orientation, named, and
  printed in its own colour from its own AMS slot, with the printer's
  machine, process and filament presets (`Clay.Settings.printer/1`) and
  Clay's process settings on top (`Clay.Export.Spec.process_settings/0`),
  plus the parts' print extras written by their plugins' export hooks
  (docs/PLUGINS.md 4.10), sliced by Bambu Studio's CLI to prove it opens and
  prints. Beside it: each build item as an STL on the bed, the plate
  pictures, the hardware list (`bom.md`, `bom.json`, `<stem>_bom.pdf`), the
  MakerWorld upload sheet (`makerworld.md`) and `report.json`.

  Each export is a package of its own, `export/<export id>/`, written in
  `export/.tmp-<export id>/` and renamed into place once `manifest.json`
  (every file's SHA256 and size, the report's included) is written last.
  Nothing writes into a package after that. The id says the scope: `full`
  (every printed part, each cut connector with its spare) or `replacement`
  (one stored connector, `Clay.CutConnections.reprint/3`). `export/latest.json`
  names the latest full package and its manifest hash. Report reads, opens and
  downloads check a package against its manifest and never put another export
  in place of one that lost or changed a file (docs/ASSEMBLY.md 4.4).

  The geometry and the 3MF are `clay-py export3mf`; orientation is
  `clay-py orient`. Config: `:bambu_cli` (the CLI binary),
  `:bambu_profiles_root` (the BBL directory), `:bambu_version` (the version), `:bambu_open`
  (the command that opens a file in Bambu Studio's GUI, before the path)
  and `:designer` (the 3MF's Designer). With no CLI configured, exports a
  plain 3MF and oriented STLs without slicing or Bambu print settings.
  """

  alias Clay.{Assembly, Cli, CutConnections, Hardware, Plates, Plugins, Project, Scene}
  alias Clay.{SafePath, Settings}
  alias Clay.Export.{Bom, MakerWorld, Spec}
  alias Clay.Plugins.Runs
  alias Clay.Scene.Object

  @version 2
  @export_id ~r/\A\d{8}-\d{6}-(full|replacement|draft)-[0-9a-f]{8}\z/
  @development "Geometry checked. Printing and repair are not yet qualified."
  @bed_type "Textured PEI Plate"
  @timeout to_timeout(minute: 30)
  @py_files ~w(export3mf.py export3mf_bambu.py export3mf_plates.py export3mf_volumes.py orient.py pieces.py printability.py)

  @type report :: map()

  @doc "The project's export folder."
  @spec dir(Project.t()) :: Path.t()
  def dir(%Project{dir: dir}), do: Path.join(dir, "export")

  @doc """
  The latest full package's 3MF, named for the project (`Clay.Project.stem/1`).
  Without one that checks, the 3MF a pre-package export wrote, `export/<stem>.3mf`.
  """
  @spec file(Project.t()) :: Path.t()
  def file(%Project{} = project) do
    case latest(project) do
      {:ok, report} -> Path.join(project.dir, report["file"])
      _ -> Path.join(dir(project), "#{Project.stem(project)}.3mf")
    end
  end

  @doc "Whether `id` is an export id: `<YYYYMMDD-HHMMSS>-<full | replacement>-<8 hex>`."
  @spec id?(term()) :: boolean()
  def id?(id), do: is_binary(id) and Regex.match?(@export_id, id)

  @doc "Package `id`'s folder, `export/<id>`."
  @spec package_dir(Project.t(), String.t()) :: Path.t()
  def package_dir(%Project{} = project, id) do
    Path.join(project.dir, package_rel(id))
  end

  defp package_rel(id) do
    if String.contains?(id, "-draft-"),
      do: ".clay/out/drafts/#{id}",
      else: "export/#{id}"
  end

  @doc "Resolves an explicit print feed under its owning parent."
  def source(project, id) when id in [nil, "main"], do: {:ok, project, "Main"}

  def source(project, "proposal-" <> id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         proposal when not is_nil(proposal) <- Clay.Repo.get(Clay.Proposals.Proposal, id),
         {:ok, target} <-
           Clay.Projects.get(
             %Clay.MCP.LocalActor{tenant_id: project.tenant_id, project_id: proposal.project_id},
             proposal.project_id
           ),
         true <- target.parent_id == project.id do
      {:ok, target, "Contender #{proposal.model || proposal.backend}"}
    else
      _ -> {:error, "That contender is no longer available in this project."}
    end
  end

  def source(project, id) when is_binary(id) do
    with {:ok, meta} <- Clay.Workpad.Drafts.get(project, id),
         do: {:ok, Clay.Workpad.Drafts.project(project, meta), meta["name"]}
  end

  def source(_project, _id), do: {:error, "Choose Main or an open draft or contender."}

  @doc """
  Renders, writes the export (4.4) into a new package and slices it. Options:

    * `objects`: part ids to export (default: every part)
    * `printer`: a `Clay.Settings.printers/0` id (default: the default printer)
    * `slice`: validate with Bambu Studio's CLI (default `true`)
    * `on_progress`: `fn stage, fraction -> ... end`
    * `predecessor`: the export id this one follows (`again/3`)
    * `replacement`: what `Clay.CutConnections.reprint/3` checked, `%{scene, object,
      stl, connection}`. The package prints that one stored connector, once: no
      render, no hook, no spare, no BOM line and no MakerWorld sheet
    * `barrier`: `fn point -> ... end`, called at `:staged` (the package is complete
      in its temporary folder) and `:published`, for tests

  Returns `{:ok, report}` (`report.json`, plus `"stale" => false` and
  `"manifest_sha256"`) or `{:error, message}`, such as a part too big for the bed
  or an export hook that failed. Operational failures retain a verified STL
  recovery package. `without_extras: true` omits saved extras for this package
  only and records what was omitted; the source stays unchanged.
  """
  @spec run(Project.t(), keyword()) :: {:ok, report()} | {:error, String.t()}
  def run(%Project{} = project, opts \\ []) do
    case opts[:source] do
      id when id in [nil, "main"] ->
        run_package(project, opts)

      id ->
        with :ok <- Clay.Hosted.local_only(),
             {:ok, source, name} <- source(project, id),
             {:ok, snapshot} <- Clay.Workpad.Drafts.print_snapshot(project, source) do
          try do
            run_package(snapshot, Keyword.merge(opts, parent: project, source_name: name))
          after
            File.rm_rf(snapshot.dir)
          end
        end
    end
  end

  defp run_package(project, opts) do
    progress = opts[:on_progress] || fn _, _ -> :ok end
    progress.("rendering parts", 0.0)

    with :ok <- Clay.Hosted.local_only(),
         {:ok, printer} <- printer(project, opts[:printer]),
         {:ok, input} <- input(project, printer, opts) do
      parent = opts[:parent] || project
      input = if opts[:parent], do: %{input | scope: "draft"}, else: input
      id = new_id(parent, input.scope)
      tmp = Path.join(Path.dirname(package_dir(parent, id)), ".tmp-#{id}")
      File.mkdir_p!(tmp)
      Clay.Export.PrintJob.staging(tmp)

      try do
        with {:ok, spec} <- spec(project, input, printer, id, tmp, opts, progress),
             {:ok, report} <- export(project, spec, input, id, tmp, opts, progress) do
          publish(parent, report, id, tmp, opts)
        end
      after
        File.rm_rf(tmp)
      end
    end
  end

  defp input(project, printer, opts) do
    case opts[:replacement] do
      nil ->
        with {:ok, _} <- render(project, broadcast: is_nil(opts[:parent])),
             # Hashed before anything is read, so an edit made meanwhile leaves this export stale.
             hash = input_hash(project, opts[:objects], printer["id"]),
             {:ok, scene} <- Scene.read(project),
             {:ok, parts} <- Spec.parts(scene, opts[:objects]),
             {:ok, bom} <- Hardware.bom(project) do
          omitted = if opts[:without_extras], do: omitted_extras(parts), else: nil
          scene = if omitted, do: without_extras(scene), else: scene
          {:ok, parts} = Spec.parts(scene, opts[:objects])

          {:ok,
           %{scope: "full", hash: hash, scene: scene, parts: parts, bom: bom, omitted: omitted}}
        end

      %{scene: %Scene{} = scene, object: %Object{} = key} = stored ->
        {:ok,
         %{scope: "replacement", hash: nil, scene: scene, parts: [key], bom: [], stored: stored}}
    end
  end

  defp spec(project, input, printer, id, tmp, opts, progress) do
    progress.("writing the hardware list", 0.02)
    bom_pdf = Bom.write(project, input.bom, tmp)

    common = %{
      "title" => project.title,
      "designer" => Application.get_env(:clay, :designer, "Clay"),
      "bom_text" =>
        if(input.bom == [], do: nil, else: Hardware.bom_text(input.bom, project.title)),
      "bed_type" => @bed_type,
      "slice" => Keyword.get(opts, :slice, true),
      "process_settings" => Spec.process_settings(),
      "publish_dir" => package_dir(opts[:parent] || project, id)
    }

    case input do
      %{scope: scope} when scope in ["full", "draft"] ->
        {:ok,
         project
         |> planner_spec(input.scene, input.parts, printer)
         |> Map.merge(common)
         |> Map.merge(%{
           "file" => Path.join(tmp, "#{Project.stem(project)}.3mf"),
           "attachments" => attachments(project, bom_pdf)
         })}

      %{scope: "replacement", stored: %{object: key} = stored} ->
        with {:ok, stl} <- snapshot(stored, tmp) do
          spec = planner_spec(project, input.scene, input.parts, printer, :one)

          {:ok,
           spec
           |> Map.merge(common)
           |> Map.merge(%{
             "hooks" => [],
             "layout" => nil,
             "parts" =>
               for(p <- spec["parts"], do: %{p | "stl" => stl, "copy_role" => "replacement"}),
             "file" => Path.join(tmp, "#{Project.stem(project)}_#{key.id}_replacement.3mf"),
             "attachments" => []
           })}
        end
    end
  end

  defp without_extras(scene) do
    %{
      scene
      | objects:
          Enum.map(scene.objects, fn part ->
            %{part | print: Map.delete(part.print || %{}, "extras")}
          end)
    }
  end

  defp omitted_extras(parts) do
    labels =
      for part <- parts,
          {plugin, entry} <- (part.print || %{})["extras"] || %{},
          label <- extras_labels(plugin, entry),
          do: label

    labels |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")
  end

  defp extras_labels("print_extras", entry) do
    for {key, label} <- [
          {"seam", "seam placement"},
          {"paint", "painted colors"},
          {"fuzzy_skin", "fuzzy skin"},
          {"settings", "custom print settings"}
        ],
        entry[key] not in [nil, [], %{}],
        do: label
  end

  defp extras_labels(_, _), do: ["additional print settings"]

  # The stored connector, copied into the package before Python reads it, so the
  # bytes that print are bytes that hash to what the cut recorded.
  defp snapshot(%{object: key, stl: stl, connection: %{"connector_sha256" => sha}}, tmp) do
    copy = Path.join([tmp, "input", "#{key.id}.stl"])
    File.mkdir_p!(Path.dirname(copy))

    cond do
      not match?({:ok, _}, File.copy(stl, copy)) ->
        {:error, "The saved bytes of #{key.id} are gone, so nothing was reprinted."}

      Runs.sha256(copy) != sha ->
        {:error,
         "The saved bytes of #{key.id} changed while Clay copied them, so nothing was reprinted."}

      true ->
        {:ok, copy}
    end
  end

  defp export(project, spec, input, id, tmp, opts, progress) do
    spec_path = Path.join(tmp, ".spec.json")
    File.write!(spec_path, Jason.encode!(spec))

    paths = Plugins.check_export_paths(project, input.parts)

    result =
      with :ok <- paths do
        Cli.py(["export3mf", "--spec", spec_path, "--out-dir", tmp],
          timeout: @timeout,
          error_event: true,
          on_event: fn
            %{"event" => "progress", "stage" => stage} = e -> progress.(stage, e["fraction"])
            _ -> :ok
          end
        )
      end

    File.rm(spec_path)

    extras_failed =
      case result do
        {:ok, done} -> Enum.any?(done["issues"] || [], &(&1["code"] == "extras_failed"))
        {:error, %{"code" => "extras_failed"}} -> true
        _ -> paths != :ok
      end

    opts = Keyword.put(opts, :extras_failed, extras_failed)

    result =
      case result do
        {:error, %{"message" => message}} -> {:error, message}
        other -> other
      end

    with {:ok, done} <- result do
      pkg = package_rel(id)
      pdf = Bom.pdf_path(project, tmp)
      full? = input.scope in ["full", "draft"]

      notes =
        if full?,
          do: Spec.notes(project, input.scene, input.parts),
          else: Spec.development(input.parts)

      done = if opts[:parent], do: parent_paths(done, opts[:parent]), else: done

      report =
        done
        |> Map.drop(["event", "elapsed_s"])
        |> Map.update("issues", [], &(&1 ++ notes))
        |> Map.merge(%{
          "version" => @version,
          "export_id" => id,
          "job_id" => opts[:job_id],
          "scope" => input.scope,
          "source" => opts[:source] || "main",
          "source_name" => opts[:source_name] || "Main",
          "copy_policy" => if(full?, do: "spares", else: "one"),
          "predecessor" => opts[:predecessor],
          "omitted_extras" => input[:omitted],
          "extras_failed" => extras_failed,
          "extras_summary" => if(extras_failed, do: omitted_extras(input.parts)),
          "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
          "input_hash" => input.hash,
          "objects" => if(full?, do: opts[:objects], else: Enum.map(input.parts, & &1.id)),
          "bom" => "#{pkg}/bom.md",
          "bom_json" => "#{pkg}/bom.json",
          "bom_pdf" => if(File.regular?(pdf), do: "#{pkg}/#{Path.basename(pdf)}"),
          "makerworld" => if(full?, do: "#{pkg}/makerworld.md"),
          "elapsed_s" => done["elapsed_s"]
        })
        |> connections(project, input)

      if full?, do: MakerWorld.write(project, report, input.bom, tmp)
      {:ok, report}
    else
      {:error, message} -> recovery(project, spec, input, id, tmp, opts, message)
    end
  end

  defp parent_paths(value, parent) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, parent_paths(item, parent)} end)

  defp parent_paths(value, parent) when is_list(value),
    do: Enum.map(value, &parent_paths(&1, parent))

  defp parent_paths(value, parent) when is_binary(value),
    do: String.replace_prefix(value, parent.dir <> "/", "")

  defp parent_paths(value, _parent), do: value

  # Retain exact input meshes on ANY export failure so the owner always has
  # downloadable STLs. They are labelled un-oriented so they never masquerade
  # as a sliced print package.
  defp recovery(project, spec, input, id, tmp, opts, message) do
    stls =
      for part <- spec["parts"] || [],
          is_binary(part["stl"]) and File.regular?(part["stl"]),
          into: %{} do
        rel = "recovery/#{part["id"]}.stl"
        target = Path.join(tmp, rel)
        File.mkdir_p!(Path.dirname(target))
        File.cp!(part["stl"], target)
        {part["id"], "#{package_rel(id)}/#{rel}"}
      end

    if map_size(stls) > 0 do
      report =
        %{
          "version" => @version,
          "export_id" => id,
          "job_id" => opts[:job_id],
          "scope" => input.scope,
          "source" => opts[:source] || "main",
          "source_name" => opts[:source_name] || "Main",
          "copy_policy" => if(input.scope in ["full", "draft"], do: "spares", else: "one"),
          "predecessor" => opts[:predecessor],
          "file" => nil,
          "sliced" => false,
          "recovery" => stls,
          "extras_failed" => opts[:extras_failed] == true,
          "extras_summary" => if(opts[:extras_failed], do: omitted_extras(input.parts)),
          "plates" => [],
          "printer_id" => spec["printer"]["id"],
          "input_hash" => input.hash,
          "objects" =>
            if(input.scope == "full", do: opts[:objects], else: Enum.map(input.parts, & &1.id)),
          "issues" => [
            %{"code" => "operational_error", "severity" => "error", "message" => message}
          ]
        }
        |> connections(project, input)

      case publish(opts[:parent] || project, report, id, tmp, Keyword.delete(opts, :barrier)) do
        {:ok, _} ->
          {:error,
           "Operational error: #{message}\nSTL recovery (original orientation): " <>
             Enum.map_join(Enum.sort(stls), ", ", fn {part, rel} -> "#{part}: #{rel}" end)}

        error ->
          error
      end
    else
      {:error, message}
    end
  end

  # A full export's cut connectors, each with its spare count and whether its stored
  # pairing still checks; a replacement's one connection, as its cut recorded it.
  defp connections(report, project, %{scope: scope} = input) when scope in ["full", "draft"] do
    checked =
      for %Object{cut_connection: %{} = cc} = o <- input.parts do
        {o, cc, CutConnections.check(project, input.scene, o.id)}
      end

    changed =
      for {o, _cc, {:error, _kind, message}} <- checked do
        Spec.issue(
          "cut_pairing_changed",
          [o.id],
          message,
          "This export prints #{o.id} as the scene has it now; a stored replacement isn't available for it."
        )
      end

    report
    |> Map.put(
      "connections",
      for {o, cc, check} <- checked do
        %{
          "connector" => o.id,
          "hosts" => Enum.map(cc["hosts"] || [], & &1["id"]),
          "pair_sha256" => cc["pair_sha256"],
          "installed" => 1,
          "spares" => Object.spares(o),
          "compatible" => match?({:ok, _}, check)
        }
      end
    )
    |> Map.update!("issues", &(&1 ++ changed))
  end

  defp connections(report, _project, %{stored: %{object: key, connection: cc}}) do
    status = cc["profile"]["status"]

    Map.put(
      report,
      "connection",
      Map.merge(cc, %{
        "connector" => key.id,
        "qualification" => %{
          "status" => status,
          "text" => if(status == "development", do: @development)
        }
      })
    )
  end

  # The report, then the manifest over every file (the report's included), then the
  # rename: a package is complete or absent.
  defp publish(project, report, id, tmp, opts) do
    barrier = opts[:barrier] || fn _ -> :ok end
    File.write!(Path.join(tmp, "report.json"), Jason.encode_to_iodata!(report, pretty: true))

    manifest =
      %{"version" => 1, "export_id" => id, "scope" => report["scope"], "files" => listing(tmp)}
      |> Jason.encode_to_iodata!(pretty: true)
      |> IO.iodata_to_binary()

    File.write!(Path.join(tmp, "manifest.json"), manifest)
    barrier.(:staged)

    publish = fn ->
      stale? =
        report["scope"] == "full" and
          report["input_hash"] !=
            compute_input_hash(project, report["objects"], report["printer_id"])

      File.rename!(tmp, package_dir(project, id))
      sha = sha256(manifest)

      if report["scope"] == "full" and is_binary(report["file"]) and not scoped?(report),
        do: point_latest(project, id, sha)

      if report["scope"] == "draft", do: point_source(project, report["source"], id, sha)
      {:ok, Map.merge(report, %{"stale" => stale?, "manifest_sha256" => sha})}
    end

    result = if opts[:publish], do: opts[:publish].(publish), else: publish.()
    if match?({:ok, _}, result), do: barrier.(:published)
    result
  end

  defp listing(tmp) do
    for path <- Path.wildcard(Path.join(tmp, "**"), match_dot: true),
        File.regular?(path),
        into: %{} do
      {Path.relative_to(path, tmp),
       %{"sha256" => Runs.sha256(path), "size" => File.stat!(path).size}}
    end
  end

  # Last finisher wins, as one rename.
  defp point_latest(project, id, sha) do
    path = latest_path(project)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode!(%{"id" => id, "manifest_sha256" => sha}))
    File.rename!(tmp, path)
  end

  defp new_id(project, scope) do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    id = "#{stamp}-#{scope}-#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

    if File.exists?(package_dir(project, id)) or
         File.exists?(Path.join(dir(project), ".tmp-#{id}")),
       do: new_id(project, scope),
       else: id
  end

  @doc """
  What `clay-py export3mf` and `clay-py plates` both read: the project's
  root, the Bambu Studio CLI and profiles, the printer, the parts with
  their hooks, the user's arrangement for that printer (Print mode's, which
  the export keeps) and the orientation cache. With `:spares` (the default) each
  part brings its spares as build items of their own (`Clay.Export.Spec.copies/5`).
  """
  @spec planner_spec(Project.t(), Scene.t(), list(), map(), :spares | :one) :: map()
  def planner_spec(%Project{} = project, scene, parts, printer, policy \\ :spares) do
    anchors = Scene.cached_anchors(project)

    %{
      "root" => project.dir,
      "bambu_cli" => cli(),
      "bambu_profiles_root" => Application.get_env(:clay, :bambu_profiles_root),
      "bambu_version" => Application.get_env(:clay, :bambu_version),
      "printer" => Spec.printer(printer),
      "hooks" => Spec.hooks(scene, parts, policy),
      "parts" => Enum.flat_map(parts, &Spec.copies(project, scene, anchors, &1, policy)),
      "layout" => Plates.custom(project, printer["id"]),
      "cache_dir" => Plates.cache_dir(project)
    }
  end

  @doc "Printer `id` of the project's account (nil: its default), or why there is none."
  @spec printer(Project.t(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def printer(project, id) do
    case Settings.printer(project, id) do
      nil ->
        {:error,
         "no printer #{inspect(id)}: Clay knows #{Settings.printers(project) |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"}

      printer ->
        {:ok, printer}
    end
  end

  @doc """
  Runs `run/2` as a `Clay.Jobs` job of kind `export`, so Print mode
  can show its stage. Returns the job id. `opts` as `run/2`'s `printer`.
  """
  @spec start(Project.t(), keyword()) :: String.t()
  def start(%Project{} = project, opts \\ []) do
    Clay.Export.PrintJob.start(project, opts)
  end

  @doc "`\"7 plates, 19 h 53 min, 646 g\"`."
  @spec summary(report()) :: String.t()
  def summary(report) do
    n = length(report["plates"])

    [
      "#{n} #{if n == 1, do: "plate", else: "plates"}",
      report["total_time_s"] && duration(report["total_time_s"]),
      report["total_grams"] && "#{round(report["total_grams"])} g"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  @doc "`\"6 h 05 min\"`, or `\"45 min\"`."
  @spec duration(number()) :: String.t()
  def duration(seconds) when is_number(seconds) do
    m = round(seconds / 60)

    case div(m, 60) do
      0 -> "#{m} min"
      h -> "#{h} h #{String.pad_leading(to_string(rem(m, 60)), 2, "0")} min"
    end
  end

  defp render(project, opts \\ []) do
    case Assembly.render(project, Keyword.put(opts, :views, false)) do
      {:ok, result} ->
        {:ok, result}

      {:error, errors} ->
        {:error,
         "the parts don't render, so nothing was exported:\n" <>
           Enum.map_join(errors, "\n", fn {id, log} -> "#{id}: #{log}" end)}
    end
  end

  # The PDFs the 3MF carries for Bambu Studio's Project tab, when they exist:
  # the hardware list just written, and the assembly guide from export_guide.
  defp attachments(project, bom_pdf) do
    guide = Path.join(dir(project), "#{Project.stem(project)}_assembly.pdf")

    ([bom_pdf && %{"kind" => "bom", "path" => bom_pdf}] ++
       [File.regular?(guide) && %{"kind" => "guide", "path" => guide}])
    |> Enum.filter(&is_map/1)
  end

  @doc """
  The latest full export's report (`export/latest.json`), checked against its
  manifest, with `"stale"`: true when the scene, a part's rendered STL, the
  exporter or an export hook changed since. Without a pointer, the report a
  pre-package export wrote, `export/report.json`, marked `"legacy"`. Nil when there
  is none, or when the latest package lost or changed its manifest or report: no
  older export stands in for it.
  """
  @spec last(Project.t()) :: report() | nil
  def last(%Project{} = project) do
    case latest(project) do
      {:ok, report} ->
        report = staleness(project, report)
        if scoped?(report), do: Map.put(report, "stale", true), else: report

      :none ->
        legacy(project)

      :error ->
        nil
    end
  end

  # A full export of some parts only (export_print with objects). It never
  # becomes latest, and an older one already there reads stale.
  defp scoped?(report), do: report["objects"] not in [nil, []]

  defp legacy(project) do
    with {:ok, body} <- File.read(Path.join(dir(project), "report.json")),
         {:ok, %{"input_hash" => hash} = report} <- Jason.decode(body) do
      printer = report["printer_id"] || "x1c"

      Map.merge(report, %{
        "legacy" => true,
        "stale" => hash != input_hash(project, report["objects"], printer)
      })
    else
      _ -> nil
    end
  end

  defp latest(project) do
    case File.read(latest_path(project)) do
      {:ok, body} ->
        with {:ok, %{"id" => id, "manifest_sha256" => sha}} <- Jason.decode(body),
             {:ok, %{"manifest_sha256" => ^sha, "scope" => "full"} = report} <-
               verified(project, id) do
          {:ok, report}
        else
          _ -> :error
        end

      {:error, :enoent} ->
        :none

      {:error, _} ->
        :error
    end
  end

  @doc "The verified last package for this explicit source, never a Main fallback."
  def last_source(project, source) when source in [nil, "main"], do: last(project)

  def last_source(project, source) do
    with {:ok, body} <- File.read(source_path(project, source)),
         {:ok, %{"id" => id, "manifest_sha256" => sha}} <- Jason.decode(body),
         {:ok, %{"scope" => "draft", "source" => ^source, "manifest_sha256" => ^sha} = report} <-
           get(project, id) do
      report
    else
      _ -> nil
    end
  end

  defp source_path(project, source),
    do: Project.path(project, "out/drafts/latest-#{sha256(source)}.json")

  defp point_source(project, source, id, sha) do
    path = source_path(project, source)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode!(%{"id" => id, "manifest_sha256" => sha}))
    File.rename!(tmp, path)
  end

  defp latest_path(project), do: Path.join(dir(project), "latest.json")

  @doc """
  Package `id`'s report, checked: its manifest names `id` and the id's scope, and
  the report's bytes match the manifest. Adds `"manifest_sha256"` and `"stale"`.
  A full export is stale when its inputs changed (`input_hash/3`); a replacement
  when its connector no longer checks (`Clay.CutConnections.check/3`) or now names
  another cut, with `"stale_reason"`. A stale package stays downloadable. Errors:
  `:unknown` (no such package), `:missing` or `:changed` (its manifest or report).
  """
  @spec get(Project.t(), String.t()) :: {:ok, report()} | {:error, :unknown | :missing | :changed}
  def get(%Project{} = project, id) do
    with {:ok, report} <- verified(project, id), do: {:ok, staleness(project, report)}
  end

  defp verified(project, id) do
    with {:ok, manifest, sha} <- manifest(project, id),
         {:ok, body} <- listed(project, id, manifest, "report.json") do
      case Jason.decode(body) do
        {:ok, %{"export_id" => ^id} = report} -> {:ok, Map.put(report, "manifest_sha256", sha)}
        _ -> {:error, :changed}
      end
    end
  end

  defp staleness(project, %{"scope" => "replacement", "connection" => c} = report) do
    reason =
      with {:ok, scene} <- Scene.read(project),
           {:ok, %{connection: now}} <-
             CutConnections.check(project, scene, c["connector"]) do
        if now["pair_sha256"] == c["pair_sha256"] and now["candidate"] == c["candidate"],
          do: nil,
          else: "#{c["connector"]} now belongs to another cut."
      else
        {:error, _kind, message} -> message
        {:error, message} -> message
      end

    Map.merge(report, %{"stale" => reason != nil, "stale_reason" => reason})
  end

  defp staleness(_project, %{"scope" => "draft"} = report),
    do: Map.put(report, "stale", false)

  defp staleness(project, report) do
    printer = report["printer_id"] || "x1c"

    Map.put(
      report,
      "stale",
      report["input_hash"] != input_hash(project, report["objects"], printer)
    )
  end

  @doc """
  The bytes of file `rel` of package `id`, after checking them against its
  manifest. Errors: `:unknown` (no such package, or `rel` isn't one of its files),
  `:missing` (a listed file is gone) and `:changed` (its bytes differ, or the
  manifest doesn't name this package).
  """
  @spec package_file(Project.t(), String.t(), String.t()) ::
          {:ok, binary()} | {:error, :unknown | :missing | :changed}
  def package_file(%Project{} = project, id, rel) when is_binary(rel) do
    with {:ok, manifest, _sha} <- manifest(project, id), do: listed(project, id, manifest, rel)
  end

  defp manifest(project, id) do
    with true <- id?(id) || {:error, :unknown},
         {:ok, %{type: :directory}} <- File.lstat(package_dir(project, id)),
         {:ok, body} <- read(project, id, "manifest.json") do
      [_, scope] = Regex.run(@export_id, id)

      case Jason.decode(body) do
        {:ok, %{"export_id" => ^id, "scope" => ^scope, "files" => %{} = files} = manifest}
        when is_map_key(files, "report.json") ->
          {:ok, manifest, sha256(body)}

        _ ->
          {:error, :changed}
      end
    else
      {:error, reason} when reason in [:missing, :changed] -> {:error, reason}
      _ -> {:error, :unknown}
    end
  end

  defp listed(project, id, manifest, rel) do
    case manifest["files"][rel] do
      %{"sha256" => sha, "size" => size} ->
        with {:ok, bytes} <- read(project, id, rel) do
          if byte_size(bytes) == size and sha256(bytes) == sha,
            do: {:ok, bytes},
            else: {:error, :changed}
        end

      _ ->
        {:error, :unknown}
    end
  end

  # Inside the project with no link on the way, or it isn't the package's.
  defp read(project, id, rel) do
    case SafePath.resolve(project.dir, Path.join(package_rel(id), rel)) do
      {:ok, path} ->
        case File.read(path) do
          {:ok, bytes} -> {:ok, bytes}
          {:error, _} -> {:error, :missing}
        end

      :error ->
        {:error, :changed}
    end
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc """
  Why package `id` can't be used, for open and download: what it is, and how to
  make a new one in its own scope. Never a reason to export anything else.
  """
  @spec refusal(Project.t(), String.t(), :unknown | :missing | :changed) :: String.t()
  def refusal(_project, id, :unknown), do: "There is no export #{id} in this project."

  def refusal(_project, id, _reason) do
    case Regex.run(@export_id, id) do
      [_, "replacement"] ->
        "Replacement export #{id} lost a file or one changed since it was made, so Clay won't use it or put another export in its place. reprint_connector makes a new replacement."

      _ ->
        "Export #{id} lost a file or one changed since it was made, so Clay won't use it or put another export in its place. export_print makes a new one."
    end
  end

  @doc """
  A successor of package `id` in its own scope, for Export again, a printer
  change or Arrange. A replacement's successor is another one-copy replacement of
  the same connector and pairing (`Clay.CutConnections.reprint/3`); a full
  export's is a full export of every part. `opts`: `printer` (default the
  package's), `slice` and `on_progress`. A package that lost or changed its
  manifest or report refuses, and nothing falls back to a full export.
  """
  @spec again(Project.t(), String.t(), keyword()) :: {:ok, report()} | {:error, String.t()}
  def again(%Project{} = project, id, opts \\ []) do
    case verified(project, id) do
      {:ok, report} ->
        opts =
          opts
          |> Keyword.update(:printer, report["printer_id"], &(&1 || report["printer_id"]))
          |> Keyword.put(:predecessor, id)

        case report do
          %{"scope" => "replacement", "connection" => %{"connector" => connector}} ->
            CutConnections.reprint(project, connector, opts)

          %{"scope" => "draft"} ->
            run(
              project,
              Keyword.merge(opts, source: report["source"], objects: report["objects"])
            )

          %{"scope" => "full"} ->
            run(project, Keyword.delete(opts, :objects))
        end

      {:error, reason} ->
        {:error, refusal(project, id, reason)}
    end
  end

  @doc """
  Picks or sets a part's print orientation (4.2, the `print_orientation`
  tool). Options: `rotate: [rx, ry, rz]` saves it in `print.rotate`;
  `auto: true` saves the best candidate; neither changes nothing. Returns
  `{:ok, %{"candidates", "best", "current", "shown", "image", "summary", "saved"}}`:
  `shown` is the orientation pictured (the saved one, else the current, else
  the best).
  """
  @spec orient(Project.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def orient(%Project{} = project, id, opts \\ []) do
    with {:ok, scene} <- Scene.read(project),
         {:ok, part} <- part(scene, id),
         {:ok, _} <- render(project) do
      current = (part.print || %{})["rotate"]
      out = Project.path(project, "out/orient/#{id}")
      File.mkdir_p!(out)
      hints = Path.join(out, "hints.json")
      File.write!(hints, Jason.encode!(Spec.hints(scene, Scene.cached_anchors(project), id)))
      show = opts[:rotate] || (!opts[:auto] && current)

      args =
        ["orient", "--mesh", Assembly.stl_path(project, id), "--out-dir", out, "--spec", hints] ++
          if(show, do: ["--rotate" | Enum.map(show, &to_string/1)], else: []) ++ ["--image"]

      with {:ok, done} <- Cli.py(args, timeout: to_timeout(minute: 10)),
           saved = opts[:rotate] || (opts[:auto] && done["best"]),
           :ok <- save_rotate(project, part, saved) do
        {:ok,
         done
         |> Map.drop(["event", "elapsed_s"])
         |> Map.merge(%{"current" => current, "saved" => saved || nil})}
      end
    end
  end

  defp part(scene, id) do
    case Scene.get(scene, id) do
      %{role: "part"} = part -> {:ok, part}
      nil -> {:error, "no object #{inspect(id)}"}
      o -> {:error, "#{id} is #{o.role}, not a part: only parts print"}
    end
  end

  defp save_rotate(_project, _part, falsy) when falsy in [nil, false], do: :ok

  defp save_rotate(project, part, rotate) do
    print = Map.put(part.print || %{}, "rotate", Enum.map(rotate, &clean/1))

    case Scene.update_object(project, part.id, %{"print" => print}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp clean(v) when is_float(v) and v == trunc(v), do: trunc(v)
  defp clean(v), do: v

  @doc """
  Opens the latest full export's 3MF in Bambu Studio's GUI with `:bambu_open`
  (`open_report/2`). Exports first (without slicing) when there is no current
  full package.
  """
  @spec open(Project.t()) :: {:ok, Path.t() | :already_open} | {:error, String.t()}
  def open(%Project{} = project) do
    with :ok <- Clay.Hosted.mac_only(),
         {:ok, report} <- current(project),
         do: open_report(project, report["export_id"])
  end

  defp current(project) do
    default = Settings.default_printer(project)

    case last(project) do
      %{"stale" => false, "objects" => nil, "printer_id" => ^default, "export_id" => id} = report
      when is_binary(id) ->
        {:ok, report}

      _ ->
        run(project, slice: false)
    end
  end

  @doc """
  Opens package `id`'s 3MF in Bambu Studio's GUI, once it checks against the
  manifest. Bambu Studio saves in place, so it gets a working copy,
  `export/open/<id>/<file>`, written from the checked bytes the first time and
  opened every time after: a save there never changes the package. A package
  that lost or changed a file refuses (`refusal/3`).
  """
  @spec open_report(Project.t(), String.t()) ::
          {:ok, Path.t() | :already_open} | {:error, String.t()}
  def open_report(%Project{} = project, id) do
    with :ok <- Clay.Hosted.mac_only() do
      with {:ok, report} <- verified(project, id),
           file when is_binary(file) <- report["file"],
           rel = Path.relative_to(file, package_rel(id)),
           {:ok, bytes} <- package_file(project, id, rel) do
        copy = Path.join([dir(project), "open", id, rel])

        # Two first opens write the same bytes; whichever rename lands, the copy is whole.
        unless File.regular?(copy) do
          tmp = "#{copy}.#{System.unique_integer([:positive])}.tmp"
          File.mkdir_p!(Path.dirname(copy))
          File.write!(tmp, bytes)
          File.rename(tmp, copy)
        end

        open_path(copy)
      else
        nil -> {:error, "Export #{id} has STL recovery only. Retry this scope to make a 3MF."}
        {:error, reason} -> {:error, refusal(project, id, reason)}
      end
    end
  end

  @doc """
  Opens any file in Bambu Studio's GUI with the `:bambu_open` command. Each
  `open` of it starts another Bambu Studio, so a file a Bambu Studio already
  has open isn't opened again: `{:ok, :already_open}` (eval runs that exported
  left a window per run on the Mac).
  """
  @spec open_path(Path.t()) :: {:ok, Path.t() | :already_open} | {:error, String.t()}
  def open_path(path) do
    with :ok <- Clay.Hosted.mac_only(), do: open_local_path(path)
  end

  defp open_local_path(path) do
    [exe | args] = Application.get_env(:clay, :bambu_open, ["open", "-a", "BambuStudio"])

    if open?(path) do
      {:ok, :already_open}
    else
      case Clay.Process.cmd(exe, args ++ [path], stderr_to_stdout: true) do
        {_, 0} -> {:ok, path}
        {out, status} -> {:error, "Bambu Studio didn't open (#{status}): #{String.trim(out)}"}
      end
    end
  end

  defp open?(path) do
    case Clay.Process.cmd("pgrep", ["-f", "BambuStudio.*" <> Regex.escape(path)],
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out) != ""
      _ -> false
    end
  end

  @doc "Bambu Studio's CLI binary (`:bambu_cli`), or nil for plain exports."
  @spec cli() :: Path.t() | nil
  def cli, do: Application.get_env(:clay, :bambu_cli)

  @doc """
  What an export depends on: the scene, each part's rendered STL, the
  catalog (its sources included), the exporter's own code, the printer, the
  user's arrangement of the plates (`Clay.Plates`) and the export-extra
  plugins' versions and hooks. Same hash, same export.
  """
  @spec input_hash(Project.t(), [String.t()] | nil, String.t()) :: String.t()
  def input_hash(%Project{} = project, objects \\ nil, printer \\ "x1c"),
    do: Clay.Export.PrintJob.input_hash(project, objects, printer)

  @doc false
  def compute_input_hash(%Project{} = project, objects, printer) do
    parts = Scene.load(project).objects |> Enum.filter(&(&1.role == "part")) |> Enum.map(& &1.id)
    py = Path.join(Application.fetch_env!(:clay, :py_project), "src/clay_py")

    [
      file_hash(Scene.path(project), true),
      Enum.map(Enum.sort(parts), &{&1, file_hash(Assembly.stl_path(project, &1))}),
      Enum.map(@py_files, &file_hash(Path.join(py, &1))),
      file_hash(Application.app_dir(:clay, "priv/hardware/index.json")),
      objects,
      cli(),
      Application.get_env(:clay, :bambu_profiles_root),
      Application.get_env(:clay, :bambu_version),
      printer,
      file_hash(Plates.custom_path(project)),
      for(
        %{"kind" => "export-extra"} = m <- Plugins.list(),
        do: {m["id"], m["version"], file_hash(Path.join(m["dir"], m["extras"]["hook"]))}
      )
    ]
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Large meshes (> 64 KB) use a stat cache keyed by mtime and size; smaller
  # config and scene files are hashed from bytes so same-size edits within one
  # POSIX second always invalidate the digest.
  @stat_cache_min_bytes 65_536

  defp file_hash(path, scene? \\ false) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular, mtime: mtime, size: size}} when size > @stat_cache_min_bytes ->
        key = {__MODULE__, path, scene?}

        case Process.get(key) do
          {^mtime, ^size, hash} ->
            hash

          _ ->
            case hash_file_bytes(path, scene?) do
              nil ->
                nil

              hash ->
                keys = Process.get(:clay_export_digest_keys, [])

                unless key in keys do
                  if length(keys) >= 256, do: Process.delete(List.last(keys))
                  Process.put(:clay_export_digest_keys, Enum.take([key | keys], 256))
                end

                Process.put(key, {mtime, size, hash})
                hash
            end
        end

      {:ok, %{type: :regular}} ->
        hash_file_bytes(path, scene?)

      _ ->
        nil
    end
  end

  defp hash_file_bytes(path, scene?) do
    case File.read(path) do
      {:ok, body} ->
        body = if scene?, do: Scene.hash_input(body), else: body
        :crypto.hash(:sha256, body)

      _ ->
        nil
    end
  end
end
