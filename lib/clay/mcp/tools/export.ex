defmodule Clay.MCP.Tools.Export do
  @moduledoc """
  Print export tools (docs/ASSEMBLY.md 4.6): `print_orientation` picks or
  sets how a part sits on the bed, `export_print` writes the Bambu-ready
  3MF, the STLs, the hardware list and the MakerWorld upload sheet, slices
  it with Bambu Studio and can open it, and `reprint_connector` prints one
  stored replacement for a cut connector. Each export is a package of its own.
  The agent never writes its own exporter or runs Bambu Studio itself.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.{Chat, CutConnections, Export, Plates, Settings}

  @vec3 %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3}

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "print_orientation",
        """
        How a part sits on the X1C's bed for printing. With `rotate`, saves it as the part's print.rotate (turned like OpenSCAD rotate([rx, ry, rz]), then set on the bed at its lowest point). With `auto: true`, scores up to 12 orientations (the six quarter turns and the largest flat faces) and saves the best: least overhang needing support, most bed contact, lowest height, flexing beams lying flat, insert holes and captive pockets opening upward. With neither, reports the current one and the best candidates. Returns the candidates and a printability picture of the orientation on the bed.\
        """,
        %{
          object: %{type: "string", description: "The part's id."},
          rotate: Map.put(@vec3, :description, "[rx, ry, rz] degrees to save."),
          auto: %{type: "boolean", description: "Save the best-scoring orientation."}
        },
        ["object"]
      ),
      tool(
        "export_print",
        """
        Starts or joins the app's scoped print job and awaits its visible render/orient/layout/slice stages. Duplicate requests for the same current plan share one job and package. Plate edits cancel superseded work and need an explicit new slice. Operational errors retain scoped STL recovery for retry. Print files for the Bambu Lab X1C (default) or the A1 mini (`printer: "a1mini"`: its 180 mm bed, its presets, the AMS lite's 4 slots, no ABS), in a new package export/<export id>/ that later exports never change: <project>.3mf with one plate per large part and the small parts packed by size (test prints first), every part named, in its print orientation and in its own scene colour (a part whose STL holds separate pieces lists each, up to 64, as a part of its Bambu Studio object, to colour or move on its own there; bodies under 0.5 mm apart, like a print-in-place joint, stay one piece): each colour gets its own AMS filament slot (named after the nearest Bambu PLA Basic colour), so a shared plate prints in several colours. X1C 0.4 nozzle, 0.20mm Standard and Bambu filament presets for each part's print.material, with Clay's process settings on top (Arachne walls, 4 loops, inner-outer-inner, crosshatch infill), pauses above captive magnet pockets. Parts' print extras (seam position and painted seam lines with location/reason notes, AMS paint, fuzzy skin, per-part settings set with the print_extras plugin) go into the 3MF too, each paint colour in a filament slot of its own. Warns when a part a plugin made is stale (rerun it first), when the design needs more than one AMS (4 colours) or a plate needs many filament changes. A cut connector prints with its spare as a separate item (<id>-spare-1), the same mesh, material and rotation; the scene keeps one installed connector. Also stl/<id>.stl per item (oriented, on the bed), plates/*.png, the hardware list (bom.md, bom.json and a PDF, each line with its buy link and packs) and makerworld.md (the MakerWorld upload form's BOM rows, a description to paste, the files to attach), with manifest.json holding every file's hash; the 3MF carries the hardware and guide PDFs. Slices every plate with Bambu Studio's CLI to prove it, and reports each plate's time, grams and filaments. The chat shows the user a card with the plates and the downloads, so the reply needs no file paths or links. The plates follow the user's own arrangement when they made one in Print mode (parts added since go into free space, and a part that no longer fits where it was is moved and reported); `plates: "auto"` gives the arrangement back to Clay's packer, which nests parts by their real outlines and turns them in 15° steps. `open: true` opens the 3MF in Bambu Studio on the Mac, only when the user asks. Use this, never a script of your own, whenever the user wants to print a multi-part design.\
        """,
        %{
          source: %{
            type: "string",
            description:
              "Explicit source: main, an open draft ID, or proposal-<contender UUID>. Draft exports snapshot inputs under the parent without changing Main."
          },
          objects: %{
            type: "array",
            items: %{type: "string"},
            description: "Part ids to export (default: every part)."
          },
          printer: %{
            type: "string",
            description:
              "Printer ID from this tenant, such as x1c or a1mini. Plates, presets and bed checks follow it."
          },
          open: %{
            type: "boolean",
            description:
              "Open it in Bambu Studio on the Mac afterwards. Only when the user asks for that: they are usually on their phone, and the downloads appear in the chat."
          },
          without_extras: %{
            type: "boolean",
            description:
              "Omit saved print extras for this package only, without changing the design. Use only when the person asks to print without them."
          },
          slice: %{
            type: "boolean",
            description: "Slice to validate (default true; false is faster)."
          },
          plates: %{
            description:
              "\"auto\" to let Clay arrange the plates again, forgetting the user's arrangement for this printer. Or the plates in order, each a list of {id, at: [x, y], turn_z}, for the account's printer only: it replaces the whole arrangement, and parts it leaves out are packed into free space. at is the bed point (mm from the front-left corner) under the centre of the part's box as it prints, before turn_z turns the part about that point by that many degrees. Example: [[{\"id\": \"base\", \"at\": [128, 128]}], [{\"id\": \"lid\", \"at\": [60, 70], \"turn_z\": 90}]]. Each part's at and turn_z come from a previous export's plates. Only when the user asks for an arrangement.",
            anyOf: [
              %{type: "string", enum: ["auto"]},
              %{
                type: "array",
                items: %{
                  type: "array",
                  items: %{
                    type: "object",
                    properties: %{
                      id: %{type: "string"},
                      at: %{type: "array", items: %{type: "number"}, minItems: 2, maxItems: 2},
                      turn_z: %{type: "number"}
                    },
                    required: ["id", "at"]
                  }
                }
              }
            ]
          }
        }
      ),
      tool(
        "reprint_connector",
        """
        One replacement for a cut connector that broke or got lost: exactly the mesh its cut saved, one copy and no spare, for its unchanged hosts, with the print settings and rotation a full export gives it. Runs no plugin, renders nothing and recuts nothing. Refuses when the connector, a host or their pairing changed since the cut, when the saved bytes are gone, and when the connector has print extras (export the whole design then). A development Snap or Press connector has checked geometry only: printing and repair are not yet qualified, and the reply says so. Each call writes a new package, export/<export id>/, that later exports never change. The chat shows the user the download, so the reply needs no file paths or links. `open: true` opens it in Bambu Studio on the Mac, only when the user asks.\
        """,
        %{
          connector: %{type: "string", description: "The cut connector's id."},
          printer: %{
            type: "string",
            description: "Printer ID from this tenant, such as x1c or a1mini."
          },
          open: %{
            type: "boolean",
            description: "Open it in Bambu Studio on the Mac afterwards. Only when the user asks."
          },
          slice: %{
            type: "boolean",
            description: "Slice to validate (default true; false is faster)."
          }
        },
        ["connector"]
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("print_orientation", args, project) do
    opts =
      [rotate: args["rotate"], auto: args["auto"] == true]
      |> Enum.reject(fn {_, v} -> v in [nil, false] end)

    case Export.orient(project, args["object"], opts) do
      {:ok, result} ->
        content = [%{type: "text", text: orientation_text(args["object"], result)}]

        ok(
          if(is_binary(result["image"]) and File.exists?(result["image"]),
            do: content ++ [image(result["image"])],
            else: content
          )
        )

      {:error, msg} ->
        error(msg)
    end
  end

  def run("export_print", args, project) do
    opts =
      [
        objects: args["objects"],
        without_extras: args["without_extras"] == true,
        printer: args["printer"],
        slice: args["slice"] != false,
        source: args["source"],
        on_progress: Clay.MCP.Progress.callback()
      ]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)

    with :ok <- if(args["open"] == true, do: Clay.Hosted.mac_only(), else: :ok),
         {:ok, printer} <- Export.printer(project, args["printer"]),
         {:ok, _, _} <- Export.source(project, args["source"]),
         :ok <-
           if(args["source"] in [nil, "main"],
             do: arrange(project, args["plates"], printer),
             else: draft_arrangement(args["plates"])
           ),
         {:ok, report} <- Clay.Export.PrintJob.run(project, opts) do
      announce(project, report)
      opened = maybe_open(project, report, args["open"] == true)
      ok([%{type: "text", text: export_text(report, opened)}] ++ sheet(project, report))
    else
      {:error, msg} -> error(msg)
    end
  end

  def run("reprint_connector", args, project) do
    opts =
      [printer: args["printer"], slice: args["slice"] != false]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)

    with :ok <- Clay.Hosted.local_only(),
         :ok <- if(args["open"] == true, do: Clay.Hosted.mac_only(), else: :ok),
         {:ok, report} <- CutConnections.reprint(project, args["connector"], opts) do
      announce(project, report)
      opened = maybe_open(project, report, args["open"] == true)
      ok([%{type: "text", text: reprint_text(report, opened)}] ++ sheet(project, report))
    else
      {:error, msg} -> error(msg)
    end
  end

  defp draft_arrangement(nil), do: :ok

  defp draft_arrangement(_),
    do: {:error, "Choose draft print orientation before printing; plates only arranges Main."}

  defp sheet(project, report) do
    sheet = report["contact_sheet"] && Path.join(project.dir, report["contact_sheet"])
    if sheet && File.exists?(sheet), do: [image(sheet)], else: []
  end

  defp arrange(_project, nil, _printer), do: :ok

  defp arrange(project, "auto", printer) do
    Plates.reset(project, printer["id"])
    :ok
  end

  # Print mode shows the account's printer, so an arrangement for another would go unseen.
  defp arrange(project, plates, printer) when is_list(plates) do
    default = Settings.default_printer(project)

    if printer["id"] == default,
      do: Plates.put_custom(project, default, plates),
      else:
        {:error,
         "plates arranges the account's printer (#{default}) only: leave printer out, or leave plates out to let Clay pack the #{printer["title"] || printer["id"]}"}
  end

  defp arrange(_project, _plates, _printer),
    do: {:error, "plates is \"auto\" or a list of plates, each a list of {id, at, turn_z}"}

  # The user is on a phone: the downloads go in the chat, where they asked for them.
  # The entry names its own package, so its links never follow a later export.
  defp announce(project, %{"scope" => "replacement"} = report) do
    Chat.append(project, :files,
      title: "Replacement #{report["connection"]["connector"]} for the #{printer_name(report)}",
      text: export_summary(report),
      image: report["contact_sheet"],
      files: [%{"label" => "3MF", "path" => report["file"]}],
      export_id: report["export_id"],
      scope: "replacement",
      manifest_sha256: report["manifest_sha256"]
    )
  end

  defp announce(project, report) do
    Chat.append(project, :files,
      title: "#{report["source_name"] || "Main"}: print files for the #{printer_name(report)}",
      text: export_summary(report),
      image: report["contact_sheet"],
      files:
        [%{"label" => "3MF", "path" => report["file"]}] ++
          if(report["bom"], do: [%{"label" => "Parts list", "path" => report["bom"]}], else: []) ++
          if(report["makerworld"],
            do: [%{"label" => "MakerWorld sheet", "path" => report["makerworld"]}],
            else: []
          ),
      export_id: report["export_id"],
      scope: report["scope"],
      manifest_sha256: report["manifest_sha256"],
      open: "export"
    )
  end

  defp export_summary(report) do
    n = length(report["plates"])
    materials = report["filaments"] |> Enum.map(&String.upcase(&1["material"])) |> Enum.uniq()

    [
      "#{n} #{plural(n, "plate")}",
      report["total_time_s"] && Export.duration(report["total_time_s"]),
      report["total_grams"] &&
        "#{round(report["total_grams"])} g #{Enum.join(materials, " and ")}",
      if(report["sliced"], do: "sliced in Bambu Studio", else: "not sliced")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp printer_name(report),
    do: String.replace_prefix(report["printer_title"] || "Bambu Lab X1C", "Bambu Lab ", "")

  # After the announcement, so a package Bambu Studio failed to open still has its card.
  defp maybe_open(_project, _report, false), do: false

  defp maybe_open(project, report, true) do
    case Export.open_report(project, report["export_id"]) do
      {:ok, :already_open} -> :already_open
      {:ok, _} -> true
      error -> error
    end
  end

  ## Text

  @doc false
  def orientation_text(id, result) do
    head =
      cond do
        result["saved"] ->
          "Saved #{id}'s print orientation: rotate #{vec(result["saved"])}."

        result["current"] ->
          "#{id} prints turned by rotate #{vec(result["current"])} (its print.rotate)."

        true ->
          "#{id} has no print.rotate yet: the export would pick rotate #{vec(result["best"])}. Pass auto: true to save it, or rotate to choose."
      end

    lines =
      result["candidates"]
      |> Enum.take(if(result["saved"], do: 6, else: 3))
      |> Enum.with_index(1)
      |> Enum.map(fn {c, i} -> "#{i}. #{candidate_line(c)}" end)

    Enum.join(
      [head, "Candidates, best first (lower score is better):" | lines] ++
        ["Pictured: #{candidate_line(result["shown"])}"],
      "\n"
    ) <>
      if(result["summary"], do: "\n" <> result["summary"], else: "")
  end

  defp candidate_line(c) do
    [w, d, h] = c["size_mm"]

    "rotate #{vec(c["rotate"])}: score #{round(c["score"])}, #{num(w)} x #{num(d)} x #{num(h)} mm, " <>
      "#{round(c["bed_contact_mm2"])} mm² on the bed, " <>
      if(c["overhang_area_mm2"] > 0,
        do: "#{round(c["overhang_area_mm2"])} mm² needs support",
        else: "no support"
      ) <>
      if(c["fits_bed"], do: "", else: ", too big for the bed") <>
      Enum.map_join(c["notes"] -- support_notes(c), "", &"; #{&1}") <> "."
  end

  defp support_notes(c), do: Enum.filter(c["notes"], &String.ends_with?(&1, "needs support"))

  @doc false
  def export_text(report, opened \\ false) do
    plates = report["plates"]
    pkg = Path.dirname(report["file"])
    materials = report["filaments"] |> Enum.map(&String.upcase(&1["material"])) |> Enum.uniq()

    totals =
      [
        report["total_time_s"] && Export.duration(report["total_time_s"]),
        report["total_grams"] &&
          "#{round(report["total_grams"])} g of #{Enum.join(materials, " and ")}"
      ]
      |> Enum.reject(&is_nil/1)

    sliced =
      cond do
        report["sliced"] ->
          "Sliced in Bambu Studio without errors."

        Enum.any?(report["issues"], &(&1["code"] == "slice_failed")) ->
          "Bambu Studio couldn't slice it."

        true ->
          "Not sliced."
      end

    head =
      "Exported #{report["file"]}#{for_printer(report)}: #{Enum.join(["#{length(plates)} #{plural(length(plates), "plate")}" | totals], ", ")}. #{sliced}"

    filaments =
      "Filaments: " <>
        Enum.map_join(report["filaments"], "; ", fn f ->
          used = f["objects"] ++ Enum.map(f["painted"] || [], &"paint on #{&1}")

          "#{f["slot"]} #{f["name"] || "colour"} #{String.upcase(f["material"])} (#{f["color"]}): #{Enum.join(used, ", ")}"
        end) <> "."

    extras =
      for %{"summary" => summary} = e <- report["extras"] || [], summary do
        "Print extras (#{e["plugin"]}): #{summary}"
      end

    settings =
      case report["process_settings"] do
        map when map_size(map) > 0 ->
          [
            "Process settings: " <>
              Enum.map_join(map, ", ", fn {k, v} -> "#{k} = #{v}" end) <> "."
          ]

        _ ->
          []
      end

    seams =
      for seam <- report["seams"] || [] do
        "Expected seams on #{seam["name"] || seam["object"]}: #{seam["position"]}. #{seam["note"]}"
      end

    plate_lines =
      for p <- plates do
        parts = Enum.map_join(p["objects"], ", ", &object_words/1)

        stats = [
          p["time_s"] && Export.duration(p["time_s"]),
          p["grams"] && "#{round(p["grams"])} g"
        ]

        stats = Enum.reject(stats, &is_nil/1)
        slots = p["filaments"] || []

        "#{p["n"]}. #{p["name"]}: #{parts}." <>
          if(stats == [], do: "", else: " #{Enum.join(stats, ", ")}.") <>
          " #{plural(length(slots), "Filament")} #{Enum.join(slots, ", ")}" <>
          if((p["filament_changes"] || 0) > 0,
            do: ", #{p["filament_changes"]} filament changes.",
            else: "."
          ) <>
          cond do
            p["support"] -> " Needs supports (turned on)."
            p["support_required"] -> " Requires supports. Enable them in your slicer."
            true -> ""
          end
      end

    moved =
      for p <- plates, m <- p["moved"] || [] do
        "#{m["id"]} on plate #{p["n"]} #{moved_why(m["reason"])}"
      end

    pauses =
      for p <- plates, pause <- p["pauses"] || [] do
        "plate #{p["n"]} at #{num(pause["z"])} mm: #{lower_first(pause["message"])}"
      end

    issues =
      report["issues"]
      |> Enum.reject(&(&1["severity"] == "info"))
      |> Enum.map(&"#{&1["severity"]}: #{&1["message"]}#{if &1["fix"], do: " Fix: #{&1["fix"]}"}")

    auto = for %{"code" => "auto_orientation", "objects" => [id]} <- report["issues"], do: id

    Enum.join(
      [head, filaments | settings] ++
        extras ++
        if(report["omitted_extras"], do: ["Left out: #{report["omitted_extras"]}."], else: []) ++
        seams ++
        plate_lines ++
        if(moved == [], do: [], else: ["Moved to fit: " <> Enum.join(moved, "; ") <> "."]) ++
        if(pauses == [], do: [], else: ["Pauses: " <> Enum.join(pauses, "; ") <> "."]) ++
        issues ++
        if(auto == [],
          do: [],
          else: [
            "Orientation picked by the export for #{Enum.join(auto, ", ")}: save it or change it with print_orientation."
          ]
        ) ++
        [
          "Also wrote #{pkg}/stl/*.stl, #{pkg}/plates/*.png, the hardware list (#{pkg}/bom.md, bom.json#{if report["attachments"] not in [nil, []], do: ", the PDF", else: ""}) and #{pkg}/makerworld.md." <>
            attachments_text(report["attachments"]) <> opened_text(opened)
        ],
      "\n"
    )
  end

  @doc false
  def reprint_text(report, opened \\ false) do
    c = report["connection"]

    sliced =
      cond do
        report["sliced"] ->
          "Sliced in Bambu Studio without errors."

        Enum.any?(report["issues"], &(&1["code"] == "slice_failed")) ->
          "Bambu Studio couldn't slice it."

        true ->
          "Not sliced."
      end

    issues =
      for %{"severity" => severity} = i <- report["issues"], severity != "info" do
        "#{severity}: #{i["message"]}#{if i["fix"], do: " Fix: #{i["fix"]}"}"
      end

    Enum.join(
      [
        "Reprinted #{c["connector"]}#{for_printer(report)} for #{Enum.map_join(c["hosts"], " and ", & &1["id"])}: #{report["file"]}, one copy and no spare, from the mesh its cut saved (sha256 #{String.slice(c["connector_sha256"], 0, 12)}). #{sliced}"
        | Enum.map(report["plates"], fn p ->
            "#{p["n"]}. #{p["name"]}: #{Enum.map_join(p["objects"], ", ", &object_words/1)}."
          end)
      ] ++ issues ++ ["Export #{report["export_id"]}." <> opened_text(opened)],
      "\n"
    )
  end

  defp opened_text(true), do: " Opened it in Bambu Studio."

  defp opened_text(:already_open),
    do: " Bambu Studio already had it open, so it wasn't opened again."

  defp opened_text({:error, msg}), do: " It didn't open in Bambu Studio: #{msg}"
  defp opened_text(_), do: ""

  # The X1C is the default printer; any other is named.
  defp for_printer(%{"printer_id" => id} = report) when id not in [nil, "x1c"],
    do: " for the #{printer_name(report)}"

  defp for_printer(_report), do: ""

  defp attachments_text(list) when list in [nil, []], do: ""
  defp attachments_text(list), do: " The 3MF carries #{Enum.join(list, " and ")}."

  defp object_words(o) do
    turn =
      case o["rotate"] do
        r when r in [[0, 0, 0], [0.0, 0.0, 0.0]] -> "as modelled"
        r -> "turned #{vec(r)}"
      end

    spot =
      o["at"] &&
        "at [#{Enum.map_join(o["at"], ", ", &mm/1)}] turn_z #{num(o["turn_z"] || 0)}#{if o["custom"], do: " where the user put it"}"

    words =
      [
        turn <> if(o["auto"], do: ", picked", else: ""),
        pieces_words(o["pieces"]),
        zones_words(o["zones"]),
        spot
      ]
      |> Enum.reject(&is_nil/1)

    "#{o["id"]} (#{Enum.join(words, ", ")})"
  end

  defp zones_words(zones) when is_list(zones) and zones != [] do
    counts = Enum.frequencies_by(zones, & &1["kind"])

    [
      counts["settings"] && "prints stronger in #{place_count(counts["settings"])}",
      counts["supports"] && "supports in #{place_count(counts["supports"])}",
      counts["no_supports"] && "no supports in #{place_count(counts["no_supports"])}"
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "; ")
    end
  end

  defp zones_words(_), do: nil

  defp place_count(1), do: "1 place"
  defp place_count(n), do: "#{n} places"

  defp pieces_words(n) when is_integer(n) and n > 1, do: "#{n} pieces"
  defp pieces_words(_), do: nil

  defp moved_why("outside"), do: "was off the plate"
  defp moved_why("overlap"), do: "sat too close to another part"
  defp moved_why("excluded"), do: "was in the printer's no-go corner"
  defp moved_why(_), do: "didn't fit where it was"

  defp plural(1, word), do: word
  defp plural(_, word), do: word <> "s"

  defp lower_first(<<c::utf8, rest::binary>>), do: String.downcase(<<c::utf8>>) <> rest
  defp lower_first(s), do: s

  defp vec(nil), do: "none"
  defp vec(v), do: "[" <> Enum.map_join(v, ", ", &num/1) <> "]"

  defp num(n) when is_float(n) and n == trunc(n), do: Integer.to_string(trunc(n))

  defp num(n) when is_float(n),
    do: :erlang.float_to_binary(n, decimals: 1) |> String.trim_trailing(".0")

  defp num(n), do: to_string(n)

  # A spot on the bed, to the hundredth export_print takes it in.
  defp mm(n) when is_float(n) and n == trunc(n), do: Integer.to_string(trunc(n))
  defp mm(n) when is_float(n), do: n |> Float.round(2) |> Float.to_string()
  defp mm(n), do: to_string(n)
end
