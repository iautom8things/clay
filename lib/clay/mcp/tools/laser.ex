defmodule Clay.MCP.Tools.Laser do
  @moduledoc """
  Laser tools (docs/LASER.md 6): `laser_materials` lists what the xTool P3
  cuts and records the user's measured sheet, `laser_check` is a laser part's
  cuttability and etchability, and `export_laser` writes the SVG sheets for
  xTool Studio. The agent never writes its own SVG.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.{Assembly, Chat, Laser, Scene}
  alias Clay.Laser.Export

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "laser_materials",
        """
        The xTool P3 (80 W CO2, 915 x 458 mm bed) and the materials Clay laser cuts: each id, thickness (the user's measured one when recorded), kerf, the smallest wall, gap and hole it cuts cleanly, its stock sheet sizes and xTool Studio preset, and which are engrave-only (slate, glass, anodized aluminium). Also the materials that must never go in a laser (PVC and vinyl, polycarbonate, ABS, foams...) and why: refuse those.
        With `material` and what the user measured, records their sheet: `thickness` (calipers), `length` (the kerf coupon's 100 mm strip as cut, which gives the kerf), `kerf` directly, and `press`, `slip`, `free` (mm added to the thickness for a slot: the coupon slot that holds, slides, falls through). clay_sheet() and clay_slot() use them, and the export's kerf offset. Re-renders the laser parts.\
        """,
        %{
          material: %{type: "string", description: "Material id to record, e.g. basswood_3."},
          thickness: %{type: "number", description: "The sheet measured with calipers, mm."},
          length: %{type: "number", description: "The kerf coupon's 100 mm strip as cut, mm."},
          kerf: %{type: "number", description: "Kerf in mm, when known directly."},
          press: %{type: "number", description: "mm added to the thickness for a press-fit slot."},
          slip: %{type: "number", description: "mm added for a slot it slides into by hand."},
          free: %{type: "number", description: "mm added for a loose slot."},
          note: %{type: "string"}
        }
      ),
      tool(
        "laser_check",
        """
        Cuttability and etchability of a laser part, like printability for a printed one, with no text before it: walls, fingers and bridges too thin for the material, slots and gaps the kerf closes, holes too small to cut, pieces that drop out of a hole once cut (the middle of an O in cut-through text) or fall between the bed's slats, engraving finer than the beam or off the part, a part too big for the bed, a material that can't be cut. Returns numbered issues with points in the part's own 2D frame and a picture: cuts red, scores blue, engraving dark, issues numbered.\
        """,
        %{id: %{type: "string", description: "The laser part. Default: the first one."}}
      ),
      tool(
        "export_laser",
        """
        Laser files for the xTool P3: every laser part laid flat on sheets of its material (test cuts on a first sheet), packed from the top left corner, cut paths offset for the kerf so parts come out the size drawn, as SVG for xTool Studio: one file per sheet and per part, in mm, every path closed, three flat colours (red cut, blue score, black engrave), in the order the laser runs them. Also each sheet's picture, settings.md (which colour is which operation in Studio, the settings for each material, Studio options to leave off) and each part's cuttability issues. The chat shows the user a card with the sheets and the downloads, so the reply needs no file paths. Use this, never an SVG of your own, whenever the user wants to cut.\
        """,
        %{
          objects: %{
            type: "array",
            items: %{type: "string"},
            description: "Laser part ids (default: every laser part)."
          },
          sheet: %{
            type: "array",
            items: %{type: "number"},
            minItems: 2,
            maxItems: 2,
            description:
              "[width, height] mm of the user's stock, when they name it. Default: the material's usual sheet."
          }
        }
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("laser_materials", %{"material" => id} = args, project) when is_binary(id) do
    values = Map.take(args, ~w(thickness length kerf press slip free note))

    if values == %{} do
      text(materials_text(project, id))
    else
      with {:ok, sheet} <- Laser.put_sheet(project, id, values) do
        rendered =
          case Assembly.render(project, views: false) do
            {:ok, _} -> "Laser parts re-rendered with it."
            {:error, failed} -> "Re-rendered; #{Enum.join(Map.keys(failed), ", ")} failed."
          end

        text("Recorded #{Laser.material(id)["title"]}: #{sheet_line(sheet)}. #{rendered}")
      else
        {:error, msg} -> error(msg)
      end
    end
  end

  def run("laser_materials", _args, project), do: text(materials_text(project, nil))

  def run("laser_check", args, project) do
    scene = Scene.load(project)

    with {:ok, id} <- target(scene, args["id"]),
         {:ok, report} <- Laser.check(project, id) do
      content = [%{type: "text", text: report["summary"]}]

      ok(
        if(is_binary(report["image"]) and File.exists?(report["image"]),
          do: content ++ [image(report["image"])],
          else: content
        )
      )
    else
      {:error, msg} -> error(msg)
    end
  end

  def run("export_laser", args, project) do
    opts = [objects: args["objects"], sheet: args["sheet"]] |> Enum.reject(&is_nil(elem(&1, 1)))

    case Export.run(project, opts) do
      {:ok, report} ->
        announce(project, report)
        sheet = report["contact_sheet"] && Path.join(project.dir, report["contact_sheet"])

        ok(
          [%{type: "text", text: export_text(report)}] ++
            if(sheet && File.exists?(sheet), do: [image(sheet)], else: [])
        )

      {:error, msg} ->
        error(msg)
    end
  end

  defp target(scene, nil) do
    case Laser.parts(scene) do
      [first | _] -> {:ok, first.id}
      [] -> {:error, ~s(no laser part: give a part laser: {"material": ...} \(laser_materials\))}
    end
  end

  defp target(scene, id) do
    case Scene.get(scene, id) do
      nil ->
        {:error, "no object #{id}"}

      o ->
        if Laser.part?(o),
          do: {:ok, id},
          else: {:error, "#{id} isn't laser cut: printability checks it"}
    end
  end

  # The user is on a phone: the downloads go in the chat.
  defp announce(project, report) do
    sheets = report["sheets"] || []

    files =
      Enum.map(sheets, &%{"label" => "Sheet #{&1["n"]} (SVG)", "path" => &1["file"]}) ++
        [%{"label" => "Settings for xTool Studio", "path" => report["settings"]}]

    Chat.append(project, :files,
      title: "Laser files for the xTool P3",
      text: Export.summary(report),
      image: report["contact_sheet"],
      files: files,
      open: "laser"
    )
  end

  ## Text

  @doc false
  def materials_text(project, only) do
    machine = Laser.machine()
    [bw, bh] = machine["bed"]

    materials =
      for {id, m} <- Enum.sort_by(Laser.materials(), &elem(&1, 0)), is_nil(only) or id == only do
        s = Laser.sheet(project, id)

        cut =
          if m["cut"] == false,
            do: "engrave and score only",
            else:
              "kerf #{s["kerf"]} mm; slots: press +#{s["press"]}, slip +#{s["slip"]}, free +#{s["free"]} mm; smallest wall #{m["min_feature"]}, gap #{m["min_gap"]}, hole #{m["min_hole"]} mm"

        stock = Enum.map_join(m["stock"] || [], ", ", fn [w, h] -> "#{w} x #{h}" end)

        "- #{id}: #{m["title"]}. #{s["thickness"]} mm thick (#{if s["source"] == "measured", do: "measured", else: "nominal: measure it"}); #{cut}. Stock #{stock} mm. Studio preset #{m["preset"] || "none"}. #{m["notes"]}"
      end

    forbidden =
      Enum.map_join(Laser.forbidden(), "\n", fn {id, f} ->
        "- #{id}: #{f["title"]}. #{f["why"]}"
      end)

    """
    #{machine["title"]}, #{machine["laser"]}, bed #{bw} x #{bh} mm. #{machine["notes"]}
    Materials (laser.material):
    #{Enum.join(materials, "\n")}#{if is_nil(only), do: "\nNever laser cut these; refuse, and say why:\n" <> forbidden, else: ""}\
    """
  end

  defp sheet_line(s),
    do:
      "#{s["thickness"]} mm thick, kerf #{s["kerf"]} mm, slots press +#{s["press"]}, slip +#{s["slip"]}, free +#{s["free"]} mm"

  @doc false
  def export_text(report) do
    sheets =
      for s <- report["sheets"] || [] do
        parts = Enum.map_join(s["parts"], ", ", & &1["id"])
        [w, h] = s["size_mm"]

        name = if s["name"] == s["material_title"], do: "", else: "#{s["name"]}: "

        "#{s["n"]}. #{name}#{s["material_title"]}, #{num(w)} x #{num(h)} mm sheet: #{parts}. About #{Export.duration(s["time_s"])}."
      end

    kerfs =
      for m <- report["materials"] || [], m["kerf"] && m["kerf"] > 0 do
        "#{Export.short_title(m["title"])}: #{num(m["kerf"] / 2)} mm per side#{if m["measured"], do: "", else: ", from its nominal kerf: the coupon measures it"}"
      end

    issues =
      for i <- report["issues"] || [] do
        "- [#{i["severity"]}] #{i["message"]}"
      end

    Enum.join(
      [
        "Exported #{Export.summary(report)} for the xTool P3."
        | sheets
      ] ++
        [
          "In xTool Studio: red is Cut, blue is Score, black is Engrave (fill); Kerf offset stays 0, since the cuts are already offset (#{Enum.join(kerfs, "; ")}). settings.md has each material's settings."
        ] ++
        if(issues == [], do: ["Every part cuts cleanly."], else: ["Issues:" | issues]),
      "\n"
    )
  end

  defp num(v) when is_float(v),
    do: v |> Float.round(3) |> then(&if(&1 == trunc(&1), do: trunc(&1), else: &1))

  defp num(v), do: v
end
