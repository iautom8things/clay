defmodule Clay.Plugins do
  @moduledoc """
  Plugins: one-call jobs the agent runs, with Clay's checks built in
  (docs/PLUGINS.md is the contract). A plugin is a folder in `plugins/` with
  a manifest; it runs as a subprocess, its outputs pass the host's gate, and
  every run that changes the scene is a revision with a provenance record.

  This module is the API; the work happens in `Clay.Plugins.*`.
  """

  alias Clay.{Jobs, Project, Scene}
  alias Clay.Plugins.{ExportHooks, Libraries, Registry, Run, Runs, Search, Stale, Text}

  @doc "The valid plugins' manifests, by id."
  @spec list() :: [map()]
  def list, do: Registry.catalog().plugins |> Map.values() |> Enum.sort_by(& &1["id"])

  @doc "Broken plugins: `[{dir, errors}]`."
  @spec broken() :: [{Path.t(), [String.t()]}]
  def broken, do: Registry.catalog().broken

  @doc "Plugin `id`'s manifest, or nil."
  @spec get(String.t()) :: map() | nil
  def get(id), do: Registry.catalog().plugins[id]

  @doc "Reads `plugins/` again."
  def reload, do: Registry.reload()

  @doc "Up to 5 `{manifest, score}` for the user's words, best first (4.14)."
  @spec search(String.t(), keyword()) :: [{map(), float()}]
  def search(query, opts \\ []), do: Search.search(Registry.catalog().index, query, opts[:kind])

  @doc "`OPENSCADPATH` with every library plugin's folders (4.9)."
  @spec openscad_path() :: String.t()
  def openscad_path, do: Libraries.openscad_path(list())

  @doc "The sha256 of every library plugin's id and version, for render cache keys (4.9)."
  @spec library_fingerprint() :: String.t()
  def library_fingerprint,
    do: Registry.catalog().fingerprint || Libraries.fingerprint([])

  @doc "plugin_describe's text: `{:ok, text}` or `{:error, msg}` for an unknown plugin."
  @spec describe(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def describe(id) do
    case get(id) do
      %{} = m ->
        {:ok, Text.describe(m)}

      nil ->
        if Clay.Hosted.enabled?() do
          {:error, Clay.Hosted.message()}
        else
          case Enum.find(broken(), fn {dir, _} -> Path.basename(dir) == id end) do
            {dir, errors} -> {:ok, Text.broken(dir, errors)}
            nil -> {:error, "There is no plugin #{id}. plugins_search finds one for a job."}
          end
        end
    end
  end

  @doc """
  Runs a plugin and waits for it: `args` are `plugin_run`'s arguments.
  Whoever starts it, a run is a `Clay.Jobs` job of kind `plugin`, so the
  phone shows its progress and can cancel it. The hosted worker has no jobs:
  there it runs in the caller. Options: `source` (`:agent` or `:user`),
  `on_progress` (`fun.(stage, fraction)`).

  Returns `{:ok, run}` (`run.json` plus `"preview_path"` and `"images"`) or
  `{:error, message}`.
  """
  @spec run(Project.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(%Project{} = project, args, opts \\ []) do
    with {:ok, plan} <- Run.plan(project, args) do
      if Clay.Hosted.role() == :worker do
        execute(project, plan, opts, opts[:on_progress])
      else
        caller = self()
        ref = make_ref()
        start_job(project, plan, opts, &send(caller, {ref, &1}))
        await(ref)
      end
    end
  end

  @doc """
  Starts a run as a `Clay.Jobs` job and returns at once, for the app:
  `{:ok, job_id}` or `{:error, message}` when the arguments don't hold.
  """
  @spec start(Project.t(), map(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def start(%Project{} = project, args, opts \\ []) do
    with {:ok, plan} <- Run.plan(project, args) do
      {:ok, start_job(project, plan, Keyword.put_new(opts, :source, :user), fn _ -> :ok end)}
    end
  end

  defp start_job(project, plan, opts, reply) do
    on_progress = opts[:on_progress]

    Jobs.start(Clay.Project.key(project), "plugin", fn update ->
      reply.({:started, self()})

      progress = fn stage, fraction ->
        update.(stage: stage, fraction: fraction)
        if on_progress, do: on_progress.(stage, fraction)
      end

      result = execute(project, plan, opts, progress)
      reply.({:done, result})

      case result do
        {:ok, run} -> {:ok, run["summary"] || "Done."}
        {:error, msg} -> {:error, msg}
      end
    end)
  end

  defp execute(project, plan, opts, progress) do
    Run.execute(project, plan, source: opts[:source] || :agent, on_progress: progress)
  rescue
    e -> {:error, "the run crashed: " <> Exception.message(e)}
  end

  defp await(ref) do
    receive do
      {^ref, {:started, pid}} ->
        monitor = Process.monitor(pid)

        receive do
          {^ref, {:done, result}} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, _pid, reason} ->
            {:error, "the run stopped: #{inspect(reason)}"}
        end
    after
      to_timeout(minute: 1) -> {:error, "the run didn't start"}
    end
  end

  @doc "Cancels the project's running plugin: `:ok`, or `:none` when nothing runs."
  @spec cancel(Project.t()) :: :ok | :none
  def cancel(%Project{} = project) do
    case Elixir.Registry.lookup(Clay.Plugins.Running, Project.key(project)) do
      [{pid, _info} | _] ->
        send(pid, :clay_plugin_cancel)
        :ok

      [] ->
        :none
    end
  end

  @doc "What runs on the project now: `%{title, object}`, or nil."
  @spec running(Project.t()) :: map() | nil
  def running(%Project{} = project) do
    case Elixir.Registry.lookup(Clay.Plugins.Running, Project.key(project)) do
      [{_pid, info} | _] -> info
      [] -> nil
    end
  end

  @doc "The project's runs from their `run.json`, newest first."
  @spec runs(Project.t()) :: [map()]
  def runs(%Project{} = project), do: Runs.list(project)

  @doc "Run `id`'s `run.json`, or nil."
  @spec get_run(Project.t(), String.t()) :: map() | nil
  def get_run(%Project{} = project, id), do: Runs.get(project, id)

  @doc ~s[Stale objects: `%{id => "knob_src changed since texture ran"}` (4.6).]
  @spec stale(Project.t(), Scene.t()) :: %{String.t() => String.t()}
  defdelegate stale(project, scene), to: Stale

  @doc "Lines for the `scene` tool: what made each derived object, and which are stale."
  @spec scene_lines(Project.t(), Scene.t()) :: [String.t()]
  defdelegate scene_lines(project, scene), to: Stale

  @doc "Problems with a part's `print.extras` (4.10)."
  defdelegate extras_errors(extras), to: ExportHooks

  @doc "The export hooks for a scene (4.10)."
  defdelegate export_hooks(scene), to: ExportHooks

  @doc "Checks saved seam files before invoking export hooks."
  defdelegate check_export_paths(project, parts), to: ExportHooks
end
