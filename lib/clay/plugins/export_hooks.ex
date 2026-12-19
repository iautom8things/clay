defmodule Clay.Plugins.ExportHooks do
  @moduledoc """
  Export extras (docs/PLUGINS.md 4.10): the `print.extras` entries
  export-extra plugins store on parts, checked against each plugin's
  `extras.schema`, and the hooks the exporter runs on the 3MF's files.
  """

  alias Clay.Plugins.{Registry, Runner, Schema}
  alias Clay.{Project, Projects, Scene}
  alias Clay.Scene.Object

  @doc """
  Problems with a part's `print.extras` (`{plugin_id => entry}`): entries of
  installed export-extra plugins are checked against their schema; an entry
  for a plugin that isn't installed is kept (the export says it skipped it).
  Works before the registry has started: then nothing is installed.
  """
  @spec extras_errors(term()) :: [String.t()]
  def extras_errors(nil), do: []

  def extras_errors(%{} = extras) do
    plugins = Registry.catalog().plugins

    Enum.flat_map(Enum.sort(extras), fn {id, entry} ->
      case plugins[id] do
        %{"kind" => "export-extra", "extras" => %{"schema" => schema}} ->
          case Schema.cast(schema, entry, "print.extras.#{id}") do
            {:ok, _} -> []
            {:error, errors} -> errors
          end

        %{} ->
          ["print.extras.#{id}: #{id} isn't an export-extra plugin"]

        nil ->
          []
      end
    end)
  end

  def extras_errors(_extras), do: [~s(print.extras must be {"plugin id": entry, ...})]

  @doc """
  The hooks to run at export, one per installed export-extra plugin that a
  part has an entry for:

      [%{plugin: id, command: [argv], env: [{name, value}], objects: %{part_id => entry}}]

  `command` runs the plugin's `extras.hook` the way 2.2 starts its entry.
  """
  @spec export_hooks(Scene.t()) :: [map()]
  def export_hooks(%Scene{objects: objects}) do
    plugins = Registry.catalog().plugins

    for {id, m} <- Enum.sort(plugins),
        m["kind"] == "export-extra",
        entries = entries(objects, id),
        entries != %{} do
      %{
        plugin: id,
        command: Runner.command(m, m["extras"]["hook"]),
        env: Runner.env(),
        objects: entries
      }
    end
  end

  @doc "Checks saved seam archives against project containment before starting export hooks."
  @spec check_export_paths(Project.t(), [Object.t()]) :: :ok | {:error, String.t()}
  def check_export_paths(project, parts) do
    errors =
      if Map.has_key?(Registry.catalog().plugins, "print_extras") do
        for part <- parts,
            kind <- ~w(enforce avoid),
            ref = get_in(part.print || %{}, ["extras", "print_extras", "seam", kind]),
            is_map(ref),
            not safe_file?(project, ref["faces"]) do
          "#{part.id}: seam.#{kind}.faces #{inspect(ref["faces"])} must be a file inside the project without symlinks: run print_extras again."
        end
      else
        []
      end

    case errors do
      [] -> :ok
      errors -> {:error, Enum.join(errors, "\n")}
    end
  end

  defp safe_file?(project, path) do
    case Projects.safe_path(project, path) do
      {:ok, path} -> File.regular?(path)
      :error -> false
    end
  end

  @doc "`[{part_id, plugin_id}]` for entries whose plugin isn't installed."
  @spec skipped(Scene.t()) :: [{String.t(), String.t()}]
  def skipped(%Scene{objects: objects}) do
    plugins = Registry.catalog().plugins

    for %Object{role: "part", print: %{"extras" => %{} = extras}} = o <- objects,
        id <- Enum.sort(Map.keys(extras)),
        not Map.has_key?(plugins, id),
        do: {o.id, id}
  end

  defp entries(objects, id) do
    for %Object{role: "part", print: %{"extras" => %{^id => entry}}} = o <- objects,
        into: %{},
        do: {o.id, entry}
  end
end
