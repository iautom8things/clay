defmodule Clay.Hardware.Check do
  @moduledoc """
  The fastener check (docs/ASSEMBLY.md 2.4): builds the spec for
  `clay-py fasteners` from the last render and returns its fasteners and
  issues. Spec and result are kept in `.clay/out/fasteners/`.
  """

  alias Clay.{Assembly, Cli, Hardware, Project, Scene}
  alias Clay.Hardware.Holes
  alias Clay.Scene.Object

  @timeout to_timeout(minute: 5)

  @doc """
  `{:ok, %{"fasteners" => [...], "issues" => [...]}}`. Renders first (from
  cache when nothing changed). `objects: [ids]` keeps only the fasteners and
  issues of those hardware objects (nuts and inserts they pair with are
  still measured).
  """
  @spec check(Project.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def check(%Project{} = project, opts \\ []) do
    with {:ok, scene} <- Scene.read(project),
         :ok <- rendered(project) do
      case spec(project, scene, Scene.cached_anchors(project)) do
        %{"hardware" => []} -> {:ok, %{"fasteners" => [], "issues" => []}}
        spec -> run(project, spec, opts[:objects])
      end
    end
  end

  # Cached per object, so this costs well under a second when nothing changed,
  # and the check never measures STLs older than the scene.
  defp rendered(project) do
    case Assembly.render(project, views: false, broadcast: not is_nil(project.area)) do
      {:ok, _} -> :ok
      {:error, failed} -> {:error, "the scene didn't render: #{inspect(failed)}"}
    end
  end

  @doc "The `clay-py fasteners` spec for `scene` at `anchors`, from the rendered STLs."
  @spec spec(Project.t(), Scene.t(), Scene.anchors()) :: map()
  def spec(project, %Scene{} = scene, anchors) do
    stl = &Assembly.stl_path(project, &1)

    parts =
      for %Object{role: role} = o <- scene.objects,
          role in ~w(part context),
          not test_print?(o),
          File.regular?(stl.(o.id)) do
        world = Scene.world_matrix(scene, o.id, anchors, 0)

        %{
          "id" => o.id,
          "role" => role,
          "stl" => stl.(o.id),
          "matrix" => world,
          "print_up" => if(role == "part", do: rotate(world, Holes.print_up(o)))
        }
      end

    hardware =
      for %Object{role: "hardware", source: source} = o <- scene.objects,
          item = Hardware.item(source["item"]) do
        holes = o.holes || %{}

        %{
          "id" => o.id,
          "item" => item,
          "length" => Hardware.length_mm(source),
          "params" => Hardware.params(source),
          "stl" => stl.(o.id),
          "copies" => Scene.instance_matrices(scene, o.id, anchors, 0),
          "holes" => holes,
          "shapes" =>
            Map.new(holes, fn {part, feature} ->
              {part, Hardware.shapes(source, feature, o.tolerance || 0, nil)}
            end),
          "parent" => o.parent,
          "joint" =>
            Enum.find_value(scene.joints, &(o.id in List.wrap(&1["hardware"]) && &1["id"]))
        }
      end

    %{"parts" => parts, "hardware" => hardware}
  end

  defp test_print?(%Object{print: %{"test" => true}}), do: true
  defp test_print?(_), do: false

  defp rotate([a, b, c, _, d, e, f, _, g, h, i | _], [x, y, z]),
    do: [a * x + b * y + c * z, d * x + e * y + f * z, g * x + h * y + i * z]

  defp run(project, spec, only) do
    dir = Project.path(project, "out/fasteners")
    File.mkdir_p!(dir)
    path = Path.join(dir, "spec.json")
    File.write!(path, Jason.encode!(spec))

    with {:ok, done} <- Cli.py(["fasteners", "--spec", path, "--out-dir", dir], timeout: @timeout) do
      result = %{
        "fasteners" => done["fasteners"] || [],
        "issues" => done["issues"] || []
      }

      File.write!(Path.join(dir, "result.json"), Jason.encode!(result, pretty: true))
      {:ok, only(result, only)}
    end
  end

  defp only(result, nil), do: result

  defp only(result, ids) do
    ids = List.wrap(ids)

    %{
      "fasteners" => Enum.filter(result["fasteners"], &(&1["id"] in ids)),
      "issues" => Enum.filter(result["issues"], &(hd(&1["objects"]) in ids))
    }
  end

  @doc "One line per issue: `! code: message Fix: ...`."
  @spec summary([map()]) :: String.t()
  def summary([]), do: "no problems"

  def summary(issues) do
    Enum.map_join(issues, "\n", fn i ->
      mark = if i["severity"] == "error", do: "!", else: "~"
      "#{mark} #{i["code"]}: #{i["message"]}" <> if(i["fix"], do: " Fix: #{i["fix"]}", else: "")
    end)
  end
end
