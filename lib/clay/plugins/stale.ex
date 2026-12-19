defmodule Clay.Plugins.Stale do
  @moduledoc """
  Which objects a plugin made are out of date (docs/PLUGINS.md 4.6). A run
  records `baseline`: the hash of its source's rendered STL right after
  placing. An object is stale when its source's current STL hash differs, or
  its source is itself stale. Hashes are cached by path, size and mtime.
  """

  alias Clay.{Assembly, Project, Scene}
  alias Clay.Plugins.Runs
  alias Clay.Scene.Object

  @table Clay.Plugins.Hashes

  @doc "Creates the hash cache; the registry calls this at boot."
  def init_cache do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  @doc ~s(`%{id => "knob_src changed since texture ran"}` for every stale object.)
  @spec stale(Project.t(), Scene.t()) :: %{String.t() => String.t()}
  def stale(%Project{} = project, %Scene{} = scene) do
    runs = runs(project, scene)

    for %Object{derived: %{}} = o <- scene.objects,
        reason = reason(project, scene, runs, o, MapSet.new([o.id])),
        into: %{},
        do: {o.id, reason}
  end

  defp reason(project, scene, runs, %Object{derived: %{"from" => from} = d}, seen) do
    src = Scene.get(scene, from)

    cond do
      is_nil(src) ->
        nil

      changed?(project, runs[d["run"]], from) ->
        "#{from} changed since #{d["plugin"]} ran"

      src.derived && not MapSet.member?(seen, from) &&
          reason(project, scene, runs, src, MapSet.put(seen, from)) ->
        "#{from} is stale itself"

      true ->
        nil
    end
  end

  defp reason(_project, _scene, _runs, _o, _seen), do: nil

  defp changed?(_project, nil, _from), do: false

  defp changed?(project, run, from) do
    case get_in(run, ["baseline", from]) do
      nil -> false
      base -> hash(Assembly.stl_path(project, from)) not in [nil, base]
    end
  end

  defp runs(project, scene) do
    for %Object{derived: %{"run" => run}} <- scene.objects,
        r = Runs.get(project, run),
        into: %{},
        do: {run, r}
  end

  @doc """
  Lines for the `scene` tool: what made each derived object and, when stale,
  how to update it.
  """
  @spec scene_lines(Project.t(), Scene.t()) :: [String.t()]
  def scene_lines(%Project{} = project, %Scene{} = scene) do
    runs = runs(project, scene)
    stale = stale(project, scene)

    Enum.flat_map(scene.objects, fn
      %Object{derived: %{} = d} = o ->
        version = get_in(runs, [d["run"], "version"])

        made =
          "#{o.id}: made by #{d["plugin"]}#{if version, do: " #{version}"} from #{d["from"]} (run #{d["run"]})"

        case stale[o.id] do
          nil ->
            [made]

          reason ->
            [made, ~s(#{o.id} is stale: #{reason}. plugin_run {"rerun": "#{o.id}"} updates it.)]
        end

      _ ->
        []
    end)
  end

  @doc """
  The sha256 of a file, cached while its inode, size and mtime stay the same
  (renders write a new file and rename it, which changes the inode).
  """
  @spec hash(Path.t()) :: String.t() | nil
  def hash(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{size: size, mtime: mtime, inode: inode}} ->
        key = {path, inode, size, mtime}

        case cached(key) do
          nil ->
            sha = Runs.sha256(path)

            if sha && :ets.whereis(@table) != :undefined,
              do: :ets.insert(@table, {path, key, sha})

            sha

          sha ->
            sha
        end

      _ ->
        nil
    end
  end

  defp cached({path, _, _, _} = key) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, path) do
        [{^path, ^key, sha}] -> sha
        _ -> nil
      end
    end
  end
end
