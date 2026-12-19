defmodule Clay.Templates do
  @moduledoc """
  Part templates (docs/TEMPLATES.md): complete part sources in
  `priv/templates/` with the fiddly base of a kind of part done right once (a
  cleat hook for the user's wall, a gridfinity foot), which carve the fixtures
  they hold. A project's copy is the user's own file from then on.
  """

  alias Clay.{Assembly, History, Project, Scad, Scene}

  @name ~r/\A[a-z0-9_]+\z/

  def dir, do: Application.app_dir(:clay, "priv/templates")

  @doc "The entries of `priv/templates/index.json`, or `[]` when there is none."
  def list do
    with {:ok, json} <- File.read(Path.join(dir(), "index.json")),
         {:ok, entries} when is_list(entries) <- Jason.decode(json) do
      Enum.filter(entries, &is_map/1)
    else
      _ -> []
    end
  end

  @doc """
  Makes part `id` from `template`: copies the template to `<id>.scad`, never
  over an existing file, adds a `part` object with that source, and renders.
  `attrs` may set:

    * `params`: new defaults written into the copy
    * `holds`: ids of the objects it carves, written as its `holds` list
    * `name` (default: the template's title), `parent`, `anchor`, `transform`
    * `material`: for a laser template, the material to cut it from (default
      the template's)

  A laser template's parts are laser parts (docs/LASER.md 8). One with
  `panels` makes a part per panel, `<id>_<panel>`, all from `<id>.scad` with
  defines `{"panel": name}`: the first is the root and takes `parent`,
  `anchor` and `transform`, the others are pinned to its anchors and joined
  by the joints the template names, a panel with `if` only when that
  parameter is on.

  Returns `{:ok, object}` (the root panel), or `{:error, msg}` when nothing
  was made. A part that was made but doesn't render is also `{:error, msg}`,
  saying so; it stays in the scene to be fixed.
  """
  def create(%Project{} = project, template, id, attrs \\ %{}) do
    result =
      History.hold(project, "user", fn _save -> create_inputs(project, template, id, attrs) end)

    with {:ok, object} <- result, do: render(project, object, template)
  end

  defp create_inputs(project, template, id, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    file = "#{id}.scad"
    path = Path.join(project.dir, file)

    with :ok <- check_name(template, "template"),
         :ok <- check_name(id, "id"),
         {:ok, source} <- read(template),
         {:ok, scene} <- Scene.read(project),
         :ok <- free(scene, id, path, file),
         {:ok, source} <- set_holds(source, scene, id, attrs["holds"]),
         {:ok, source} <- set_params(source, template, attrs["params"] || %{}),
         entry = Enum.find(list(), %{}, &(&1["name"] == template)),
         {:ok, laser} <- laser(entry, attrs["material"]),
         :ok <- write_new(path, file, source) do
      base = object(id, file, source, attrs) |> put_laser(laser)
      {objects, joints} = panels(base, entry, attrs["params"] || %{})

      case Scene.add_objects(project, objects, joints) do
        {:ok, [object | _]} ->
          {:ok, object}

        {:error, msg} ->
          File.rm(path)
          {:error, msg}
      end
    end
  end

  defp laser(%{"laser" => default}, material), do: {:ok, %{"material" => material || default}}
  defp laser(_entry, nil), do: {:ok, nil}

  defp laser(_entry, _material),
    do:
      {:error,
       "material is for laser templates; this one prints (print.material sets a filament)"}

  defp put_laser(object, nil), do: object
  defp put_laser(object, laser), do: Map.put(object, "laser", laser)

  # A panel template's parts: the root as made, the rest pinned to its anchors.
  defp panels(base, %{"panels" => [root | rest]} = entry, params) do
    id = base["id"]
    pid = fn panel -> "#{id}_#{panel}" end

    rest =
      Enum.filter(
        rest,
        &(is_nil(&1["if"]) or on?(Map.get(params, &1["if"], default(entry, &1["if"]))))
      )

    objects =
      [
        base
        |> Map.merge(%{"id" => pid.(root["panel"]), "name" => panel_name(base, root)})
        |> Map.put("source", Map.put(base["source"], "defines", %{"panel" => root["panel"]}))
        | for p <- rest do
            base
            |> Map.drop(~w(parent anchor transform))
            |> Map.merge(%{
              "id" => pid.(p["panel"]),
              "name" => panel_name(base, p),
              "parent" => pid.(root["panel"]),
              "anchor" => p["anchor"],
              "source" => Map.put(base["source"], "defines", %{"panel" => p["panel"]})
            })
          end
      ]

    joints =
      for p <- rest do
        %{
          "id" => "#{pid.(p["panel"])}_#{p["joint"]}",
          "type" => p["joint"],
          "a" => pid.(p["panel"]),
          "b" => pid.(p["to"]),
          "purpose" => purpose(p)
        }
      end

    {objects, joints}
  end

  defp panels(base, _entry, _params), do: {[base], []}

  defp panel_name(base, p), do: "#{base["name"]}: #{p["panel"]}"

  defp purpose(%{"joint" => "glue", "panel" => panel, "to" => to}),
    do: "The #{panel}'s finger joints are glued into the #{to}'s."

  defp purpose(%{"joint" => "rests", "panel" => panel}),
    do:
      "The #{panel} sits on the walls' top fingers, which keep it from sliding, and lifts straight off."

  defp default(entry, param), do: get_in(entry, ["params", param, "default"])

  defp on?(v) when is_number(v), do: v != 0
  defp on?(v) when is_binary(v), do: v not in ["", "0", "false"]
  defp on?(v), do: v == true

  defp check_name(name, what) do
    if is_binary(name) and name =~ @name,
      do: :ok,
      else: {:error, "#{what} must match [a-z0-9_]+, not #{inspect(name)}"}
  end

  @doc "The source of `template`, `{:error, msg}` naming the others when there is none."
  def source(template) do
    with :ok <- check_name(template, "template"), do: read(template)
  end

  defp read(template) do
    case File.read(Path.join(dir(), "#{template}.scad")) do
      {:ok, source} ->
        {:ok, source}

      {:error, _} ->
        names = Enum.map_join(list(), ", ", & &1["name"])
        {:error, "no template #{inspect(template)} (templates: #{names})"}
    end
  end

  defp free(scene, id, path, file) do
    cond do
      Scene.get(scene, id) -> {:error, "#{id} is already in the scene: pick another id"}
      File.exists?(path) -> {:error, "#{file} already exists"}
      true -> :ok
    end
  end

  defp set_holds(source, _scene, _id, nil), do: {:ok, source}

  defp set_holds(source, scene, id, holds) when is_list(holds) do
    missing = for h <- holds, h == id or not is_binary(h) or is_nil(Scene.get(scene, h)), do: h

    if missing == [] do
      with :error <- Scad.set_holds(source, holds),
           do: {:error, "this template has no holds list"}
    else
      known = scene.objects |> Enum.map(& &1.id) |> Kernel.--([id]) |> Enum.join(", ")
      {:error, "holds: no object #{Enum.map_join(missing, ", ", &inspect/1)} (objects: #{known})"}
    end
  end

  defp set_holds(_source, _scene, _id, _holds), do: {:error, "holds must be a list of object ids"}

  defp set_params(source, template, params) when is_map(params) do
    Enum.reduce_while(params, {:ok, source}, fn {name, value}, {:ok, source} ->
      case Scad.set_param(source, to_string(name), value) do
        {:ok, source} ->
          {:cont, {:ok, source}}

        {:error, _} ->
          known = source |> Scad.params() |> Enum.map_join(", ", & &1.name)
          {:halt, {:error, "#{template} has no parameter #{name} (parameters: #{known})"}}
      end
    end)
  end

  defp set_params(_source, _template, _params),
    do: {:error, "params must be a map of name to value"}

  defp write_new(path, file, source) do
    case File.write(path, source, [:exclusive]) do
      :ok -> :ok
      {:error, :eexist} -> {:error, "#{file} already exists"}
      {:error, reason} -> {:error, "can't write #{file}: #{:file.format_error(reason)}"}
    end
  end

  defp object(id, file, source, attrs) do
    title = with [_, title] <- Regex.run(~r{^//\s*title:\s*(.+?)\s*$}m, source), do: title

    %{
      "id" => id,
      "name" => attrs["name"] || title || id,
      "role" => "part",
      "source" => %{"type" => "scad", "file" => file},
      "parent" => attrs["parent"],
      "anchor" => attrs["anchor"],
      "transform" => attrs["transform"]
    }
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp render(project, object, template) do
    case Assembly.render(project, views: false) do
      {:error, %{} = failed} when is_map_key(failed, object.id) ->
        {:error,
         "Made #{object.id} from #{template}, but it doesn't render:\n#{failed[object.id]}"}

      _rendered_or_others_failed ->
        {:ok, object}
    end
  end
end
