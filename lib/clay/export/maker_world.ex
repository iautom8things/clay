defmodule Clay.Export.MakerWorld do
  @moduledoc """
  `makerworld.md` in a full export's package, the sheet for uploading a design to MakerWorld
  (docs/ASSEMBLY.md 4.4). MakerWorld takes a bill of materials as a web form,
  not a file: on page 2 of the upload, "requires non-3D-printed parts?" Yes
  opens a picker for Maker's Supply parts (by product ID, quantity in packs)
  and a list of "other parts" (name, quantity, note; no link field, so the
  link goes in the note). The sheet gives those rows in the form's order, a
  description ready to paste, and the files to attach.
  """

  alias Clay.{Export, Project}
  alias Clay.Hardware.Sources

  @doc """
  Writes the sheet for `report` (the export's) and the BOM `lines` into `out`, the
  package's folder. Returns its path.
  """
  @spec write(Project.t(), map(), [map()], Path.t()) :: Path.t()
  def write(%Project{} = project, report, lines, out) do
    path = Path.join(out, "makerworld.md")
    File.write!(path, sheet(project, report, lines))
    path
  end

  @doc "The sheet's Markdown."
  @spec sheet(Project.t(), map(), [map()]) :: String.t()
  def sheet(%Project{} = project, report, lines) do
    {bambu, other} = Enum.split_with(lines, &(&1["buy_from"]["vendor"] == "bambu"))

    Enum.join(
      [
        "# MakerWorld upload: #{project.title}",
        "",
        "MakerWorld takes the bill of materials as a form on its upload page, not as a file. Fill it in from the tables below, in the form's order.",
        "",
        "## Files to attach",
        "",
        "| Upload field | File |",
        "|---|---|",
        "| #{if plain?(report), do: "Model", else: "Print profile"} | `#{report["file"]}`: #{print_summary(report)} |",
        "| Assembly guide | #{guide(project)} |",
        "| Model pictures | `#{Path.dirname(report["file"])}/plates/plate_<n>.png` shows each plate; add photos of the printed model |",
        "",
        "## Bill of materials",
        "",
        ~s(On page 2, answer "Yes" to "requires non-3D-printed parts?".),
        ""
      ] ++
        makers_supply(bambu) ++
        filaments(report) ++
        other_parts(other) ++
        [
          "## Description",
          "",
          "Paste this into the description field:",
          "",
          "```text",
          description(project, report, lines),
          "```",
          ""
        ],
      "\n"
    )
  end

  defp print_summary(report) do
    Enum.join(
      Enum.reject([Export.summary(report), report["printer"], report["process"]], &is_nil/1),
      ", "
    ) <>
      if(plain?(report), do: "; plain 3MF, configure and slice before printing", else: "") <>
      if(report["attachments"] not in [nil, []],
        do: "; carries #{Enum.map_join(report["attachments"], " and ", &Path.basename/1)}",
        else: ""
      )
  end

  defp plain?(report), do: Enum.any?(report["issues"] || [], &(&1["code"] == "plain_3mf"))

  defp guide(project) do
    rel = "export/#{Project.stem(project)}_assembly.pdf"

    if File.regular?(Path.join(project.dir, rel)),
      do: "`#{rel}`",
      else: "none yet: make the assembly guide (`export_guide`), then export again"
  end

  defp makers_supply([]),
    do: ["### Maker's Supply parts", "", "None: no part comes from Bambu's store.", ""]

  defp makers_supply(lines) do
    rows =
      for l <- lines do
        s = l["buy_from"]

        "| #{s["code"]} | #{l["packs"]} | #{l["count"]} of #{l["packs"] * s["pack"]} | #{s["title"]} |" <>
          " #{l["note"] || ""} |"
      end

    [
      "### Maker's Supply parts",
      "",
      "Type each product ID into the picker and set the quantity, which counts packs.",
      "",
      "| Product ID | Packs | Pieces used | Product | Note |",
      "|---|---|---|---|---|"
    ] ++ rows ++ [""]
  end

  defp filaments(report) do
    rows =
      for f <- report["filaments"] || [] do
        "| #{f["slot"]} | #{String.upcase(f["material"])} | #{f["name"] || "?"} | #{f["color"]} | #{Enum.join(f["objects"], ", ")} |"
      end

    [
      "### Filaments",
      "",
      if(plain?(report),
        do:
          "Scene colours for reference. Set materials and colours in your slicer; the plain 3MF carries geometry only.",
        else:
          "Bambu's nearest colour to each part's; the 3MF keeps the exact one. Pick these in the filament list if you want them on the page."
      ),
      "",
      "| Slot | Material | Bambu colour | Hex | Parts |",
      "|---|---|---|---|---|"
    ] ++ rows ++ [""]
  end

  defp other_parts([]), do: ["### Other parts", "", "None.", ""]

  defp other_parts(lines) do
    rows =
      for l <- lines do
        "| #{cell(l["title"] || l["buy"])} | #{l["count"]} | #{cell(note(l))} |"
      end

    ["### Other parts", "", "| Name | Quantity | Note |", "|---|---|---|"] ++ rows ++ [""]
  end

  # The note carries the spec, the link, and why Bambu's wasn't picked.
  defp note(l) do
    Enum.join(
      Enum.reject(
        [l["buy"] <> ".", "#{Sources.name(l["buy_from"])}: #{l["buy_from"]["url"]}", l["note"]],
        &is_nil/1
      ),
      " "
    )
  end

  defp cell(text), do: String.replace(text, "|", "/")

  defp setting_words({"wall_generator", v}), do: "#{String.capitalize(v)} walls"
  defp setting_words({"wall_loops", v}), do: "#{v} wall loops"
  defp setting_words({"wall_sequence", v}), do: "#{v} order"
  defp setting_words({"sparse_infill_pattern", v}), do: "#{v} infill"
  defp setting_words({k, v}), do: "#{k} #{v}"

  @doc "The description to paste: what it is, how it prints, the hardware with links, the tools."
  @spec description(Project.t(), map(), [map()]) :: String.t()
  def description(%Project{} = project, report, lines) do
    settings = Enum.map_join(report["process_settings"] || %{}, ", ", &setting_words/1)

    plates =
      for p <- report["plates"] do
        "#{p["n"]}. #{p["name"]}" <>
          if(p["time_s"], do: ", #{Export.duration(p["time_s"])}", else: "") <>
          if(p["grams"], do: ", #{round(p["grams"])} g", else: "")
      end

    colours =
      Enum.map_join(report["filaments"] || [], "; ", fn f ->
        "#{f["name"] || f["color"]} #{String.upcase(f["material"])} (#{Enum.join(f["objects"], ", ")})"
      end)

    hardware =
      for l <- lines do
        "- #{l["count"]} × #{l["buy"]}: #{Sources.name(l["buy_from"])} #{l["buy_from"]["url"]}" <>
          if(l["note"], do: " (#{l["note"]})", else: "")
      end

    tools = lines |> Enum.map(& &1["tool"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    Enum.join(
      [
        "#{project.title}, designed in Clay for the Bambu Lab X1 Carbon.",
        "",
        "Printing: #{Export.summary(report)} on #{report["printer"]}" <>
          if(report["process"], do: ", #{report["process"]}", else: "") <>
          if(settings != "", do: " with #{settings}.", else: "."),
        "#{if plain?(report), do: "Scene colours for reference", else: "Colours (one AMS slot each)"}: #{colours}.",
        "Plates:" | plates
      ] ++
        if(lines == [],
          do: ["", "No hardware: every piece is printed."],
          else: ["", "Hardware:" | hardware]
        ) ++
        if(tools == [], do: [], else: ["", "Tools: #{Enum.join(tools, ", ")}."]) ++
        ["", "The assembly guide PDF walks through every step."],
      "\n"
    )
  end
end
