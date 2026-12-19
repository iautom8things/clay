defmodule Clay.Plugins.Runs do
  @moduledoc """
  Run folders and provenance (docs/PLUGINS.md 4.7):
  `<project>/.clay/plugins/runs/<run id>/` with `request.json`, `run.json`,
  `in/`, `out/`, `work/`, `stderr.log`, `events.jsonl` and `preview.png`.
  Mesh sources point into `out/`, so a run folder never changes once its run
  is done, and pruning keeps every run a scene or a revision names.
  """

  alias Clay.Project

  @keep 20
  @run_id ~r/\d{8}-\d{6}-[a-z0-9_]+-[0-9a-f]{4}/

  @doc "Where project's runs live."
  def root(%Project{} = project), do: Project.path(project, "plugins/runs")

  @doc "Run `id`'s folder."
  def dir(%Project{} = project, id), do: Path.join(root(project), id)

  @doc "A run folder's path relative to the project, as scene sources name it."
  def rel(id), do: ".clay/plugins/runs/#{id}"

  @doc "The pattern of a run id, `YYYYMMDD-HHMMSS-<plugin>-<4 hex>`."
  def id_pattern, do: @run_id

  @doc "Makes a new run folder for `plugin_id` with empty `in/`, `out/` and `work/`. Returns its id."
  @spec create(Project.t(), String.t()) :: String.t()
  def create(%Project{} = project, plugin_id) do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    id = "#{stamp}-#{plugin_id}-#{:crypto.strong_rand_bytes(2) |> Base.encode16(case: :lower)}"
    dir = dir(project, id)

    if File.exists?(dir) do
      create(project, plugin_id)
    else
      for sub <- ~w(in out work), do: File.mkdir_p!(Path.join(dir, sub))
      id
    end
  end

  @doc "Writes `run.json`."
  @spec write(Project.t(), map()) :: :ok
  def write(%Project{} = project, %{"id" => id} = run) do
    path = Path.join(dir(project, id), "run.json")
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, Jason.encode_to_iodata!(run, pretty: true))
    File.rename!(tmp, path)
  end

  @doc "Run `id` from its `run.json`, or nil."
  @spec get(Project.t(), String.t()) :: map() | nil
  def get(%Project{} = project, id) when is_binary(id) do
    if id =~ @run_id and not String.contains?(id, "/") do
      with {:ok, body} <- File.read(Path.join(dir(project, id), "run.json")),
           {:ok, %{} = run} <- Jason.decode(body) do
        run
      else
        _ -> nil
      end
    end
  end

  def get(_project, _id), do: nil

  @doc "Every finished run, newest first."
  @spec list(Project.t()) :: [map()]
  def list(%Project{} = project) do
    project
    |> ids()
    |> Enum.sort(:desc)
    |> Enum.map(&get(project, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp ids(project) do
    case File.ls(root(project)) do
      {:ok, names} -> Enum.filter(names, &(&1 =~ @run_id))
      _ -> []
    end
  end

  @doc """
  Deletes runs nothing needs: keeps every run the current `scene.json` or any
  revision's `scene.json` names, plus the newest 20.
  """
  @spec prune(Project.t()) :: :ok
  def prune(%Project{} = project) do
    named =
      [
        Project.path(project, "scene.json")
        | Path.wildcard(Project.path(project, "history/*/scene.json"))
      ]
      |> Enum.flat_map(fn path ->
        case File.read(path) do
          {:ok, text} -> @run_id |> Regex.scan(text) |> List.flatten()
          _ -> []
        end
      end)
      |> MapSet.new()

    project
    |> ids()
    |> Enum.sort(:desc)
    |> Enum.drop(@keep)
    |> Enum.reject(&MapSet.member?(named, &1))
    |> Enum.each(&File.rm_rf(dir(project, &1)))
  end

  @doc "The sha256 of a file, hex; nil when it can't be read."
  @spec sha256(Path.t()) :: String.t() | nil
  def sha256(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        hash =
          io
          |> IO.binstream(1_048_576)
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()
          |> Base.encode16(case: :lower)

        File.close(io)
        hash

      _ ->
        nil
    end
  end
end
