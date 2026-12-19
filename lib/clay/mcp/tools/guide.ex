defmodule Clay.MCP.Tools.Guide do
  @moduledoc """
  The assembly guide's MCP tools (docs/ASSEMBLY.md 5.4): `guide`,
  `edit_guide` and `export_guide`.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.{Chat, Guide, Project, Scene}
  alias Clay.Guide.Page

  @camera %{
    type: ["object", "null"],
    description:
      "null for the automatic camera, or {\"azimuth\": deg, \"elevation\": deg, \"zoom\": n}.",
    properties: %{
      azimuth: %{type: "number"},
      elevation: %{type: "number"},
      zoom: %{type: "number"}
    }
  }

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "guide",
        "The assembly guide: step by step, which parts and hardware go where, in what order and which way they move into place. Made from check_assembly's sequence when there is none or the design changed since; `regenerate: true` makes it again (steps you edited keep their text). Returns one step per line and a contact sheet of the step pictures. Read it after check_assembly passes, and fix titles or notes that read wrong with edit_guide.",
        %{regenerate: %{type: "boolean", description: "Default false."}}
      ),
      tool(
        "edit_guide",
        "Edit one step of the assembly guide: its title, notes, tools or camera. The edit survives the guide being made again. `step` is a number, a step id, or \"intro\" (then `notes` is the guide's intro sentence). Returns the step and its picture.",
        %{
          step: %{
            anyOf: [%{type: "integer"}, %{type: "string"}],
            description: "Step number, step id, or \"intro\"."
          },
          title: %{
            type: "string",
            description: "Imperative, plain: \"Slide the tray in from the front\"."
          },
          notes: %{type: "string", description: "What to watch for, in one or two sentences."},
          tools: %{type: "array", items: %{type: "string"}},
          camera: @camera
        },
        ["step"]
      ),
      tool(
        "export_guide",
        "Write the assembly guide for the user to keep and share: a picture per step (export/guide/step_<nn>.png), one self-contained web page and a PDF (export/<stem>_assembly.html and .pdf) with the printed parts, the hardware to buy and the tools. Never write your own guide or PDF script. Returns the files and the PDF's first page.",
        %{
          formats: %{
            type: "array",
            items: %{type: "string", enum: ["png", "html", "pdf"]},
            description: "Default all three."
          }
        }
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("guide", args, project) do
    current = Guide.load(project)

    result =
      if args["regenerate"] == true or Guide.stale?(current, Guide.report(project)),
        do: Guide.generate(project),
        else: {:ok, current}

    with {:ok, guide} <- result,
         {:ok, scene} <- Scene.read(project) do
      sheet =
        case Guide.pictures(project, guide, scene) do
          {:ok, pics} ->
            Page.contact_sheet(guide, pics, Project.path(project, "out/guide/contact.png"))

          {:error, _} ->
            nil
        end

      ok([%{type: "text", text: guide_text(guide)} | images([sheet])])
    else
      {:error, msg} -> error(msg)
    end
  end

  def run("edit_guide", %{"step" => step} = args, project) do
    attrs = Map.take(args, ~w(title notes tools camera))

    with {:ok, guide, edited} <- Guide.edit_step(project, step, attrs) do
      case edited do
        nil ->
          text("Intro: #{guide["intro"]}")

        s ->
          pic =
            with {:ok, scene} <- Scene.read(project),
                 {:ok, pics} <- Guide.pictures(project, guide, scene),
                 do: Map.new(pics)[s["n"]],
                 else: (_ -> nil)

          ok([%{type: "text", text: Guide.line(s)} | images([pic])])
      end
    else
      {:error, msg} -> error(msg)
    end
  end

  def run("edit_guide", _args, _project), do: error("edit_guide needs `step`.")

  def run("export_guide", args, project) do
    formats = args["formats"] || ~w(png html pdf)

    case Guide.export(project, formats) do
      {:ok, %{files: files, pages: pages, preview: preview} = result} ->
        {pngs, others} = Enum.split_with(files, &String.ends_with?(&1, ".png"))

        lines =
          ["Wrote the assembly guide:"] ++
            Enum.map(
              others,
              &"- #{&1}#{if pages && String.ends_with?(&1, ".pdf"), do: " (#{pages} pages)", else: ""}"
            ) ++
            if(pngs == [], do: [], else: ["- #{length(pngs)} step pictures in export/guide/"]) ++
            if(result[:stale],
              do: [
                "",
                "The design changed since the guide was made and making it again failed, so these are the last guide's steps. Run check_assembly and guide."
              ],
              else: []
            ) ++
            [
              "",
              "MakerWorld takes the PDF as the model's assembly guide; export the print files again (export_print) to put it in the 3MF. The chat shows the user a card with the downloads, so the reply needs no file paths or links."
            ]

        announce(project, files, pages, pngs)
        ok([%{type: "text", text: Enum.join(lines, "\n")} | images([preview])])

      {:error, msg} ->
        error(msg)
    end
  end

  # The user is on a phone: the downloads go in the chat, where they asked for them.
  defp announce(project, files, pages, pngs) do
    labels = %{".pdf" => "PDF", ".html" => "Web page"}

    Chat.append(project, :files,
      title: "Assembly guide",
      text:
        Enum.join(
          Enum.reject(
            [steps(project), pages && "#{pages} pages as a PDF"],
            &(&1 in [nil, false])
          ),
          ", "
        ),
      image: List.first(pngs),
      files:
        for(
          ext <- [".pdf", ".html"],
          f <- files,
          Path.extname(f) == ext,
          do: %{"label" => labels[ext], "path" => f}
        ),
      open: "assemble"
    )
  end

  defp steps(project) do
    case Guide.load(project) do
      %{"steps" => [_ | _] = steps} -> "#{length(steps)} steps"
      _ -> nil
    end
  end

  defp guide_text(guide) do
    edited = Enum.count(guide["steps"], & &1["edited"])

    ([
       "Assembly guide for #{guide["title"]}: #{length(guide["steps"])} steps#{if edited > 0, do: ", #{edited} edited", else: ""}.",
       "Intro: #{guide["intro"]}"
     ] ++
       Enum.map(guide["steps"], &Guide.line/1) ++
       [
         "",
         "Fix any title or note that reads wrong with edit_guide; export it with export_guide."
       ])
    |> Enum.join("\n")
  end

  defp images(paths), do: for(p <- paths, is_binary(p), File.regular?(p), do: image(p))
end
