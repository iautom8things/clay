defmodule Clay.MCP.Tools.Plugins do
  @moduledoc """
  The three fixed plugin tools (docs/PLUGINS.md 5): `plugins_search` finds
  one for a job in the user's own words, `plugin_describe` prints its params,
  examples and guide, and `plugin_run` runs it, checks the output, places it
  and saves a revision. The catalog is data, so these never change shape
  whatever plugins exist.
  """

  @behaviour Clay.MCP.ToolGroup

  import Clay.MCP.ToolGroup

  alias Clay.Plugins
  alias Clay.Plugins.{Manifest, Text}

  @impl Clay.MCP.ToolGroup
  def definitions do
    [
      tool(
        "plugins_search",
        "Find a plugin for a job: texturing, splitting to fit a printer bed, repairing or simplifying scans, tolerance tests, threads, gridfinity, labels, lithophanes and embossing, AMS colours and fuzzy skin, STEP import. Pass the user's own words.",
        %{
          query: %{type: "string", description: "What the user asked for, in their words."},
          kind: %{
            type: "string",
            enum: Manifest.kinds(),
            description: "Only plugins of this kind."
          }
        },
        ["query"]
      ),
      tool(
        "plugin_describe",
        "A plugin's inputs, params with their defaults, examples, limits and its guide: the best practice to apply without being asked. Read it before a plugin's first plugin_run.",
        %{plugin: %{type: "string", description: "The plugin's id, from plugins_search."}},
        ["plugin"]
      ),
      tool(
        "plugin_run",
        "Run a plugin (find one with plugins_search, read plugin_describe first). Clay renders the inputs, runs it, checks the output (closed, size, triangles), puts it in the scene and saves a revision. Returns a picture: look at it. rerun remakes an object a plugin made, with new params or after its source changed; revert takes a plugin's change out.",
        %{
          plugin: %{
            type: "string",
            description: "The plugin's id. Not needed with rerun or revert."
          },
          inputs: %{
            type: "object",
            description:
              "Input slot name to an object id, a list of object ids, or a project-relative file, as plugin_describe lists them."
          },
          params: %{
            type: "object",
            description:
              "Params as plugin_describe lists them; leave out the ones whose default fits."
          },
          place: %{
            type: "string",
            enum: ["derive", "new"],
            description:
              "Transforms only: derive (default) changes the object in place; new keeps it and adds <id>_<plugin> beside it."
          },
          plan: %{
            type: "boolean",
            description: "Plugins that can plan: show what it would do and change nothing."
          },
          rerun: %{
            type: "string",
            description:
              "An object a plugin made: run the same plugin again (params override) on its source's current geometry, or, for one a generator added (a lithophane, labels), with the same inputs, keeping where its outputs were put."
          },
          revert: %{
            type: "string",
            description:
              "An object a plugin made: take the plugin's change back out, in a revision of its own."
          }
        }
      )
    ]
  end

  @impl Clay.MCP.ToolGroup
  def run("plugins_search", %{"query" => query} = args, _project) do
    text(Text.search(query, Plugins.search(query, kind: args["kind"]), Plugins.list()))
  end

  def run("plugin_describe", %{"plugin" => id}, _project) do
    case Plugins.describe(id) do
      {:ok, text} -> text(text <> catalog(id))
      {:error, msg} -> error(msg)
    end
  end

  def run("plugin_run", args, project) do
    args = Map.drop(args, ["project"])

    opts =
      [source: :agent, on_progress: Clay.MCP.Progress.callback()]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)

    case Plugins.run(project, args, opts) do
      {:ok, %{"reverted" => id} = r} ->
        lines = [
          "Removed #{r["title"]} from #{id}: it has #{r["source"]}'s geometry again, and #{r["source"]} is gone.",
          r["render_error"] && "It didn't render: #{r["render_error"]}",
          r["revision"] &&
            "Saved as revision ##{r["revision"]}#{if r["before"], do: "; restore ##{r["before"]} to undo"}."
        ]

        ok([
          %{type: "text", text: lines |> Enum.reject(&is_nil/1) |> Enum.join("\n")} | pictures(r)
        ])

      {:ok, run} ->
        ok([%{type: "text", text: Text.run(run) <> saved(run, project)} | pictures(run)])

      {:error, msg} ->
        error(msg)
    end
  end

  # Colors and the print file name a colour after Bambu's filament it matches, so the agent
  # painting with print_extras gets the same catalog.
  defp catalog("print_extras") do
    lines =
      Enum.map_join(Clay.Filaments.lines(), "\n", fn l ->
        "#{l["line"]}, material #{l["material"]}: " <>
          Enum.map_join(l["colors"], ", ", &"#{&1["name"]} #{&1["color"]}")
      end)

    "\nFilament catalog: a colour with one of these hexes in that material prints as that spool, any other as a custom colour.\n" <>
      lines
  end

  defp catalog(_id), do: ""

  # Where the pictures are, so show_image can put one in the chat.
  defp saved(run, project) do
    case picture_paths(run) do
      [] -> ""
      paths -> "\nSaved: " <> Enum.map_join(paths, ", ", &Path.relative_to(&1, project.dir))
    end
  end

  defp pictures(run), do: run |> picture_paths() |> Enum.map(&image/1)

  defp picture_paths(run) do
    [run["preview_path"] | run["images"] || []]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.filter(&File.regular?/1)
    |> Enum.take(3)
  end
end
