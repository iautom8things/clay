defmodule Clay.Proposals.Files do
  @moduledoc "Copies authored files and shared inputs without links or other project state."
  alias Clay.{Project, SafePath}
  alias Clay.Assembly.Sources
  alias Clay.Workpad.Drafts

  # Small files copy faster in-process (bypassing file_server_2 with :raw I/O)
  # than spawning a `cp -c` subprocess per file.
  @clone_threshold 256 * 1024

  @doc """
  Scans `parent` once so a proposal round can clone every contender folder in
  parallel without repeating the directory walk, scene load or check reads.
  """
  def plan(parent, images) do
    {:ok, real_parent} = SafePath.resolve(parent.dir, ".")

    inputs =
      Enum.flat_map(
        ~w(.clay/media .clay/frames .clay/traces .clay/plugins/runs .clay/objects .clay/out/scene.json .clay/out/objects .clay/out/negative .clay/out/views.png),
        &tree(real_parent, &1)
      )

    shared =
      case list_dir(Project.clay_dir(parent)) do
        {:ok, names} ->
          for name <- names,
              String.starts_with?(name, ["reference.", "analysis"]),
              rel <- tree(real_parent, ".clay/" <> name),
              do: rel

        _ ->
          []
      end

    authored =
      case list_dir(parent.dir) do
        {:ok, names} ->
          for name <- names,
              not String.starts_with?(name, "."),
              name not in ~w(export exports node_modules __pycache__),
              rel <- tree(real_parent, name),
              do: rel

        _ ->
          []
      end

    paths = (Drafts.main_files(parent) ++ inputs ++ shared ++ authored ++ images) |> Enum.uniq()

    entries =
      for rel <- paths,
          {:ok, file} <- [resolve_under(real_parent, rel)],
          {:ok, %{type: :regular, size: size}} <- [File.lstat(file, [:raw])],
          relative = Path.relative_to(file, real_parent),
          do: {Path.join(parent.dir, relative), relative, size}

    scene = Clay.Scene.load(parent)
    parents = MapSet.new(scene.objects, & &1.parent)

    # Match Scene.save/2: do not materialize an unparented implicit reference scan into the
    # fork's scene.json, or its hash will drift from parent's baseline with zero edits.
    persisted =
      Enum.filter(
        scene.objects,
        &(not &1.implicit? or &1.role != "reference" or MapSet.member?(parents, &1.id))
      )

    scene_map =
      %{scene | objects: persisted}
      |> Clay.Scene.to_map()
      |> Map.update!("objects", &Enum.map(&1, fn o -> Map.delete(o, "implicit") end))

    %{
      entries: entries,
      scene_path: Clay.Scene.path(parent),
      scene_map: scene_map,
      scene_ids: Enum.map(scene.objects, & &1.id),
      checks: Clay.Assembly.printability_results(parent)
    }
  end

  def clone(parent, directory, images, planned \\ nil) do
    planned = planned || plan(parent, images)
    {:ok, real_dst} = SafePath.resolve(directory, ".")

    mapping =
      planned.entries
      |> Map.new(fn {from, relative, _size} -> {from, Path.join(directory, relative)} end)
      |> Map.put(Project.path(parent, "clay.scad"), Path.join(directory, ".clay/clay.scad"))

    Enum.each(planned.entries, fn {from, relative, size} ->
      unless from == planned.scene_path do
        {:ok, to} = SafePath.resolve_under(real_dst, relative)
        File.mkdir_p!(Path.dirname(to))

        if Path.extname(from) == ".scad" do
          {:ok, bytes} = :file.read_file(from, [:raw])
          :ok = :file.write_file(to, Sources.rewrite_paths(bytes, from, mapping), [:raw])
        else
          clone_file!(from, to, size)
        end
      end
    end)

    scene = rewrite(planned.scene_map, mapping)
    :ok = :file.write_file(Path.join(real_dst, ".clay/scene.json"), Jason.encode!(scene), [:raw])
    fork = %{parent | dir: directory}

    Clay.Workpad.Drafts.Copy.stage_project_renders(parent, fork,
      copied: planned.scene_ids,
      checks: planned.checks
    )

    :ok
  end

  @doc false
  def clone_file!(from, to, size \\ nil) do
    bytes =
      case size do
        n when is_integer(n) ->
          n

        _ ->
          case File.lstat(from, [:raw]),
            do: (
              {:ok, %{size: n}} -> n
              _ -> 0
            )
      end

    if bytes >= @clone_threshold do
      case System.cmd("cp", ["-c", "--", from, to], stderr_to_stdout: true) do
        {_, 0} -> :ok
        _ -> raw_cp!(from, to)
      end
    else
      raw_cp!(from, to)
    end
  end

  defp raw_cp!(from, to) do
    case :file.read_file(from, [:raw]) do
      {:ok, data} ->
        case :file.write_file(to, data, [:raw]) do
          :ok -> :ok
          _ -> File.cp!(from, to)
        end

      _ ->
        File.cp!(from, to)
    end
  end

  defp rewrite(map, paths) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, rewrite(value, paths)} end)

  defp rewrite(list, paths) when is_list(list), do: Enum.map(list, &rewrite(&1, paths))
  defp rewrite(value, paths) when is_binary(value), do: Map.get(paths, value, value)
  defp rewrite(value, _), do: value

  defp resolve_under(real_root, path) do
    case Path.type(path) do
      :relative -> SafePath.resolve_under(real_root, path)
      _ -> SafePath.resolve(real_root, path)
    end
  end

  defp tree(real_root, rel) do
    with {:ok, file} <- SafePath.resolve_under(real_root, rel) do
      case File.lstat(file, [:raw]) do
        {:ok, %{type: :regular}} ->
          [rel]

        {:ok, %{type: :directory}} ->
          case list_dir(file) do
            {:ok, names} -> Enum.flat_map(names, &tree(real_root, Path.join(rel, &1)))
            _ -> []
          end

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp list_dir(dir) do
    with {:ok, names} <- :prim_file.list_dir(dir),
         do: {:ok, Enum.map(names, &IO.chardata_to_string/1)}
  end
end
