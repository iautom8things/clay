defmodule Clay.MCP.Tools.Workpad do
  @moduledoc "Working notes and dimensioned sheets for the local drafting area."
  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup
  alias Clay.{Chat, Cli, Project, Projects, Workpad}

  @kinds ~w(measurement decision assumption problem)

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      sheet_definition(),
      tool(
        "post_note",
        """
        Post one line to the drafting area, which the person watches beside your turn: a measurement you took, a decision you settled, an assumption they may want to correct, or a problem a check found. They read it at once. It changes nothing in the design and it isn't your reply. Pass `image` when the note is about a picture.\
        """,
        %{
          kind: %{type: "string", enum: @kinds},
          text: %{
            type: "string",
            description:
              "One line, at most 200 characters, with units: \"Reference pocket: 17 mm wide, 40 mm tall\"."
          },
          image: %{
            type: "string",
            description: "Optional: a project-relative picture, such as the path a look saved."
          },
          anchor: %{
            type: "object",
            description:
              "Optional callout on an object in this Main or draft feed. Point uses the object's local mm coordinates.",
            properties: %{
              object: %{type: "string"},
              point: %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3}
            },
            required: ["object"],
            additionalProperties: false
          }
        },
        ~w(kind text)
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("post_note", args, project) do
    with :ok <- kind(args["kind"]),
         {:ok, line} <- line(args["text"]),
         {:ok, area} <- note_area(project, args["draft"]),
         {:ok, target} <- note_target(project, args["draft"]),
         {:ok, anchor} <- note_anchor(target, args["anchor"]) do
      :global.trans({{__MODULE__, Project.key(project)}, self()}, fn ->
        if note_count(project) >= 30 do
          text("Not posted: this turn already has 30 notes. Keep working.")
        else
          with {:ok, pictures} <- picture(project, args) do
            fields = %{source: "post_note", note: args["kind"], text: line, pictures: pictures}
            fields = fields |> Map.merge(area) |> Map.merge(anchor)
            Chat.append(project, :pad_item, fields)

            Workpad.studio_emit(
              Workpad.studio_context(target),
              :note,
              if(fields[:anchor], do: [fields.anchor["object"]], else: []),
              Map.take(fields, [:text, :note, :anchor, :pictures])
            )

            Workpad.prune(project)
            text(Workpad.posted())
          else
            {:error, message} -> error(message)
          end
        end
      end)
    else
      {:error, message} -> error(message)
    end
  end

  def run("draw_sheet", args, project) do
    with :ok <- Clay.Hosted.local_only(),
         :ok <- sheet_keys(args),
         {:ok, directory} <- sheet_path(project, ".clay/out/sheets") do
      File.mkdir_p!(directory)
      stem = "#{System.os_time(:millisecond)}_#{System.unique_integer([:positive])}"
      rel = ".clay/out/sheets/#{stem}.png"
      spec = Path.join(directory, "#{stem}.json")

      with {:ok, output} <- sheet_path(project, rel) do
        try do
          File.write!(spec, Jason.encode!(Map.take(args, ~w(title views))))

          case Cli.py(["sheet", "--spec", spec, "--out", output, "--root", project.dir],
                 timeout: to_timeout(second: 30)
               ) do
            {:ok, result} ->
              structured = Path.join(directory, "#{stem}.sheet")
              File.write!(structured, Jason.encode!(result["sheet"]))

              sheet = %{
                sheet: Project.url(project, structured),
                image: Project.url(project, output)
              }

              prune_sheets(directory)
              views = length(args["views"])
              view_word = if views == 1, do: "view", else: "views"
              dims = Enum.join(result["dims"], ", ")

              ok([
                %{
                  type: "text",
                  text:
                    "Sheet drawn, #{views} #{view_word}. Saved: #{rel}\nDimensions: #{dims}\nRead it before you model: does everything fit, and does each sweep clear what it passes?"
                },
                image(output)
              ])
              |> Map.put(:sheet, sheet)

            {:error, reason} ->
              error(reason)
          end
        after
          File.rm(spec)
        end
      else
        {:error, message} -> error(message)
      end
    else
      {:error, message} -> error(message)
    end
  rescue
    e in [File.Error, File.RenameError] ->
      error(
        "Could not save the sheet. Check that .clay/out/sheets is a writable folder inside the project. #{Exception.message(e)}"
      )
  end

  defp sheet_keys(args) do
    if Enum.all?(Map.keys(args), &(&1 in ~w(title views project))) do
      :ok
    else
      {:error, "Pass title and views only. Sheets choose their own project output path."}
    end
  end

  defp sheet_path(project, rel) do
    case Projects.safe_path(project, rel) do
      {:ok, path} ->
        {:ok, path}

      :error ->
        {:error, ".clay/out/sheets must be a folder inside the project, with no symlinks."}
    end
  end

  defp prune_sheets(directory) do
    directory
    |> File.ls()
    |> case do
      {:ok, names} -> names
      {:error, _} -> []
    end
    |> Enum.flat_map(fn name ->
      case Regex.run(~r/^(\d+)_\d+\.png$/, name) do
        [_, time] -> [{String.to_integer(time), name}]
        _ -> []
      end
    end)
    |> Enum.sort(:desc)
    |> Enum.drop(40)
    |> Enum.each(fn {_, name} ->
      File.rm(Path.join(directory, name))
      File.rm(Path.join(directory, Path.rootname(name) <> ".sheet"))
    end)
  end

  defp sheet_definition do
    tool(
      "draw_sheet",
      """
      Draw a dimensioned 2D sheet before modelling a new design. This takes seconds, without OpenSCAD. Read its picture before making the first part. Use 1–4 views (Plan and Side), up to 400 shapes total, in mm. All views share a scale. Positive Y is up; positive angles turn counterclockwise. Roles: body (default), pocket, held, axis. Each shape accepts an optional label. Views accept optional origin:[x,y,z] in bounded finite mm and plane:{u:[x,y,z],v:[x,y,z]} with perpendicular unit axes. Defaults: first view XY, later views XZ, origin zero. Use the same coordinates as the model.
      Shapes: rect {at:[x,y],size:[w,h]} uses a low corner; circle {at:[x,y],d}; poly {points:[[x,y],...],closed:true}; line {from:[x,y],to:[x,y]}; grid {at:[first centre],count:[nx,ny],pitch:[dx,dy],d OR size}; sweep {outline:[[x,y],...],pivot:[x,y],angle:[start,end]} OR {outline,along:[dx,dy]}. The outline is at zero degrees. A sweep draws the rest, two intermediate ghosts, the end and an arrow. Show anything moving, including a lid and the held item lifting out. Dims: {from:[x,y],to:[x,y],offset:mm,label:optional}; offset is perpendicular to the measured line, and numbers come from geometry. A dim label names the thing (pocket, rim) and carries no number. Keep labels short and separate dimension offsets. Do not pass an output path.
      """,
      %{
        title: %{type: "string", maxLength: 80},
        views: %{
          type: "array",
          minItems: 1,
          maxItems: 4,
          items: %{
            type: "object",
            properties: %{
              name: %{type: "string"},
              origin: %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3},
              plane: %{
                type: "object",
                properties: %{
                  u: %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3},
                  v: %{type: "array", items: %{type: "number"}, minItems: 3, maxItems: 3}
                },
                required: ["u", "v"],
                additionalProperties: false
              },
              shapes: %{type: "array", maxItems: 400, items: %{type: "object"}},
              dims: %{type: "array", items: %{type: "object"}}
            },
            required: ["shapes"]
          }
        }
      },
      ~w(title views)
    )
  end

  defp kind(kind) when kind in @kinds, do: :ok
  defp kind(_), do: {:error, "Choose kind measurement, decision, assumption or problem."}

  defp line(text) when is_binary(text) do
    cond do
      String.trim(text) == "" -> {:error, "Write a nonempty note."}
      String.length(text) > 200 -> {:error, "Keep the note to at most 200 characters."}
      String.contains?(text, ["\n", "\r"]) -> {:error, "Keep the note on one line."}
      true -> {:ok, String.trim(text)}
    end
  end

  defp line(_), do: {:error, "Write a nonempty note as text."}

  defp picture(project, %{"image" => rel}) do
    case Workpad.copy_picture(project, rel) do
      {:ok, saved} -> {:ok, [saved]}
      {:error, message} -> {:error, message}
    end
  end

  defp picture(_project, _args), do: {:ok, []}

  defp note_area(_project, id) when id in [nil, "", "null"], do: {:ok, %{}}

  defp note_area(project, id) do
    with {:ok, meta} <- Clay.Workpad.Drafts.get(project, id),
         do: {:ok, %{area_id: meta["id"], area_name: meta["name"]}}
  end

  defp note_count(project), do: Chat.note_count(project, @kinds)

  defp note_target(project, id) when id in [nil, "", "null"], do: {:ok, project}
  defp note_target(project, id), do: Clay.Workpad.Drafts.project(project, id)

  defp note_anchor(_project, nil), do: {:ok, %{}}

  defp note_anchor(project, %{"object" => id} = anchor) do
    with true <- Enum.all?(Map.keys(anchor), &(&1 in ~w(object point))),
         true <-
           is_nil(anchor["point"]) or
             (is_list(anchor["point"]) and length(anchor["point"]) == 3 and
                Enum.all?(anchor["point"], &is_number/1)),
         {:ok, scene} <- Clay.Scene.read(project),
         %Clay.Scene.Object{} <- Clay.Scene.get(scene, id) do
      {:ok, %{anchor: anchor}}
    else
      _ ->
        {:error, "Anchor must name an object in this feed and an optional local [x, y, z] point."}
    end
  end

  defp note_anchor(_project, _anchor),
    do: {:error, "Anchor must name an object in this feed and an optional local [x, y, z] point."}
end
