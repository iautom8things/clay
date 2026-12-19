defmodule Clay.MCP.Tools.Drafts do
  @moduledoc "Tools for local drafts and copying named objects between them."
  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup
  alias Clay.MCP.{DraftCalls, Tools}
  alias Clay.{Chat, Project, Projects}
  alias Clay.Workpad.Drafts
  alias Clay.Workpad.Drafts.Copy

  @ids %{type: "array", items: %{type: "string"}}

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "open_draft",
        """
        Open a separate rough draft area to design one thing in focus. A draft has its own files, scene and renders. Nothing in it reaches the main design, other drafts or History until you copy it. It starts empty, or from the objects you name. Afterwards pass draft with its id to Clay's tools and write files in the returned folder. Reuse a draft that already holds the part.
        """,
        %{
          name: %{
            type: "string",
            description: "A name the person reads, such as Sliding lid. At most 40 characters."
          },
          objects: Map.put(@ids, :description, "Objects in main to bring in and change."),
          context:
            Map.put(@ids, :description, "Objects in main to bring in frozen, to design against.")
        },
        ~w(name)
      ),
      tool(
        "list_drafts",
        "Open drafts: id, name, objects, frozen context, and which pulled objects have changed where they came from.",
        %{}
      ),
      tool(
        "copy_objects",
        """
        Copy named objects from main or a draft into main or another draft, with their files, volumes, hardware, fixtures, plugin results and joints. The first copy into a new project replaces its starter box. Pass remove: [ids] to remove destination objects or joints in the same change, or objects: [] for a removal alone. Replacing parts keeps destination joints. The result reports a kept Main joint that touches a replaced part when both ends are present in the draft, including context, and the draft lacks that joint. Name joint ids in remove to delete them. Changes nothing else in the destination. The draft stays open. Into main, updates the person's 3D view and returns a look; undo and History work as on any turn. Into a draft, the next look renders it.
        """,
        %{
          from: %{type: "string", description: "main or an open draft's id."},
          to: %{type: "string", description: "main or an open draft's id."},
          objects: @ids,
          remove:
            Map.put(
              @ids,
              :description,
              "Destination objects or joints to remove in the same change."
            ),
          replace: %{
            type: "boolean",
            description: "Replace existing ids. Refused if they changed since you pulled them."
          },
          as: %{
            type: "string",
            enum: ["context"],
            description:
              "Frozen context to fit against or pin to. Only into a draft. It cannot be copied out."
          }
        },
        ~w(from to objects)
      ),
      tool(
        "discard_draft",
        "Delete a draft's files and renders. Its pictures and notes stay in the drafting area. Cannot be undone.",
        %{
          draft: %{type: "string", description: "The open draft's id."}
        },
        ~w(draft)
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("open_draft", args, project) do
    opts = [
      objects: Map.get(args, "objects", []),
      context: Map.get(args, "context", []),
      turn: Clay.Agent.turn(project.id)
    ]

    case Drafts.open(project, args["name"], opts) do
      {:ok, meta} ->
        target = Drafts.project(project, meta)

        objects =
          case Drafts.read_scene(target) do
            {:ok, scene} -> Enum.map_join(scene.objects, ", ", & &1.id)
            {:error, message} -> message
          end

        contents = if objects == "", do: "empty", else: "with " <> objects
        warning = if meta["warning"], do: "\nNothing was brought in: #{meta["warning"]}", else: ""

        text(
          ~s(Draft #{meta["id"]} is open, #{contents}. Pass `draft: "#{meta["id"]}"` to Clay's tools, and write its files in `.clay/drafts/#{meta["id"]}/`.) <>
            warning <> Enum.map_join(meta["notices"] || [], "", &("\n" <> &1))
        )

      {:error, message} ->
        error(message)
    end
  end

  def run("list_drafts", _args, project) do
    case Drafts.list(project) do
      [] -> text("No drafts are open. Use open_draft to start one.")
      areas -> text(Enum.map_join(areas, "\n", &describe(project, &1)))
    end
  end

  def run("discard_draft", args, project) do
    case Drafts.discard(project, args["draft"]) do
      :ok ->
        text(
          "Discarded draft #{args["draft"]}. Its pictures and notes are still in the drafting area."
        )

      {:error, message} ->
        error(message)
    end
  end

  def run("copy_objects", args, project) do
    opts = [
      replace: Map.get(args, "replace", false),
      as: args["as"],
      remove: Map.get(args, "remove", []),
      turn: Clay.Agent.turn(project.id)
    ]

    source = if args["from"] == "main", do: nil, else: draft_meta(project, args["from"])
    names = destination_names(project, args["to"])
    source_names = destination_names(project, args["from"])

    DraftCalls.running("copy_objects", source, fn ->
      case Copy.copy(project, args["from"], args["to"], args["objects"], opts) do
        {:ok, report} ->
          files = report.files |> Map.keys() |> Enum.sort() |> Enum.join(", ")

          headline =
            if report.copied == [],
              do: "Removed #{Enum.join(report.removed, ", ")} from #{args["to"]}.",
              else:
                "Copied #{Enum.join(report.copied, ", ")} into #{args["to"]}." <>
                  if(report.removed == [],
                    do: "",
                    else: " Removed #{Enum.join(report.removed, ", ")}."
                  )

          left_out = Enum.filter(report.notices, &String.starts_with?(&1, "Left out joint "))
          headline = Enum.join([headline | left_out], " ")

          headline = if files == "", do: headline, else: headline <> " Files: #{files}."
          headline = Enum.join([headline | report.notices -- left_out], "\n")

          round_note =
            if args["to"] == "main",
              do: Clay.Proposals.main_copy_note(project, report.copied ++ report.removed)

          headline = if round_note, do: headline <> "\n" <> round_note, else: headline

          result =
            if args["to"] == "main" do
              result = Tools.changed(project, args, headline)

              unless result.isError,
                do: Chat.broadcast(Project.key(project), {:area, :copied, args["from"]})

              result
            else
              with {:ok, dst} <- Drafts.project(project, args["to"]) do
                src =
                  case args["from"] do
                    "main" ->
                      project

                    id when is_binary(id) ->
                      case Drafts.project(project, id) do
                        {:ok, d} -> d
                        _ -> nil
                      end

                    _ ->
                      nil
                  end

                Clay.Assembly.sync_manifest(dst,
                  from: src,
                  parent: project,
                  copied: report.copied,
                  as: args["as"]
                )
              end

              text(headline <> "\nNot rendered yet: your next look with draft renders it.")
            end

          result =
            if report.removed == [] do
              result
            else
              removed = Enum.map_join(report.removed, ", ", &Map.get(names, &1, humanize(&1)))

              summary =
                if report.copied == [],
                  do: "Removed the #{removed}",
                  else: "Copied the parts and removed the #{removed}"

              Map.put(result, :copy_summary, summary)
            end

          if args["to"] == "main" and left_out != [] do
            warning =
              Enum.map_join(left_out, " ", fn notice ->
                "Left out joint " <> rest = notice
                id = rest |> String.split(":", parts: 2) |> hd()
                "Left out the #{Map.get(source_names, id, "joint " <> humanize(id))}."
              end)

            Map.put(result, :copy_warning, warning)
          else
            result
          end

        {:error, message} ->
          error(message)
      end
    end)
  end

  defp destination_names(project, to) when is_binary(to) do
    target = if to == "main", do: {:ok, project}, else: Drafts.project(project, to)

    with {:ok, target} <- target,
         {:ok, scene} <- Drafts.read_scene(target) do
      objects =
        Map.new(scene.objects, fn o ->
          name =
            if Projects.placeholder?(target, o.source["file"]),
              do: "starter box",
              else: o.name || humanize(o.id)

          {o.id, name}
        end)

      joints =
        Map.new(scene.joints, fn joint ->
          a = Map.get(objects, joint["a"], humanize(joint["a"]))
          b = Map.get(objects, joint["b"], humanize(joint["b"]))
          {joint["id"], "joint between #{a} and #{b}"}
        end)

      Map.merge(joints, objects)
    else
      _ -> %{}
    end
  end

  defp destination_names(_project, _to), do: %{}

  defp humanize(id) when is_binary(id), do: ClayWeb.Chat.Turn.humanize(id)
  defp humanize(_id), do: "part"

  defp draft_meta(project, id) do
    case Drafts.get(project, id) do
      {:ok, meta} -> Map.put(meta, :project, project)
      _ -> nil
    end
  end

  defp describe(project, meta) do
    case Drafts.read_scene(Drafts.project(project, meta)) do
      {:ok, scene} -> describe_scene(project, meta, scene)
      {:error, message} -> ~s(#{meta["id"]} "#{meta["name"]}": #{message})
    end
  end

  defp describe_scene(project, meta, scene) do
    context = Map.keys(meta["context"] || %{})

    objects =
      scene.objects
      |> Enum.reject(&(&1.id == "reference"))
      |> Enum.map(fn object ->
        suffix = if object.id in context, do: " (context)", else: ""
        object.id <> suffix
      end)
      |> Enum.join(", ")

    objects = if objects == "", do: "empty", else: objects
    moved = changed_origins(project, meta)
    ~s(#{meta["id"]} "#{meta["name"]}": #{objects}. Changed #{meta["at"]}.#{moved})
  end

  defp changed_origins(project, meta) do
    Drafts.origin_changes(project, meta)
    |> Enum.group_by(fn {_id, from} -> from end, fn {id, _from} -> id end)
    |> Enum.sort()
    |> Enum.map_join("", fn {from, ids} ->
      " Changed in #{from}: #{ids |> Enum.sort() |> Enum.join(", ")}."
    end)
  end
end
