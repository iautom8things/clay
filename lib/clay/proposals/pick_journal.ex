defmodule Clay.Proposals.PickJournal do
  @moduledoc false
  alias Clay.{Project, Projects, Scene}

  # Keep the previous bytes until the verdict commits. A restart can finish a
  # fully written pick or put every affected file back before serving requests.
  def run(project, prepared, revision, save, persist, commit, opts \\ []) do
    boundary(opts, :before_journal)
    data = stage(project, prepared, revision)
    :ok = persist.(data)

    result =
      try do
        install(project, data, "new", opts)
        boundary(opts, :before_history)

        with result when result == :unchanged or elem(result, 0) == :ok <-
               save.("Picked a proposal"),
             :ok <- boundary(opts, :before_commit),
             :ok <- commit.(revision) do
          :ok
        else
          error ->
            rollback(project, data)
            error
        end
      rescue
        error ->
          rollback(project, data)
          reraise error, __STACKTRACE__
      catch
        kind, reason ->
          rollback(project, data)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    if result == :ok do
      boundary(opts, :after_commit)
      clean(project, data)
    end

    result
  end

  defp stage(project, prepared, revision) do
    rel = ".clay/proposals/pick-" <> Ecto.UUID.generate()
    {:ok, base} = Projects.safe_path(project, rel)
    scratch = %{project | dir: Path.join(base, "new")}
    File.mkdir_p!(Project.clay_dir(scratch))
    :ok = Scene.save(scratch, prepared.scene)
    files = Map.put(prepared.report.files, ".clay/scene.json", File.read!(Scene.path(scratch)))

    entries =
      for {name, bytes} <- files do
        {:ok, destination} = Projects.safe_path(project, name)

        before =
          case File.read(destination) do
            {:ok, body} ->
              write(base, "before", name, body)
              digest(body)

            {:error, :enoent} ->
              nil

            {:error, reason} ->
              raise File.Error, reason: reason, action: "read", path: destination
          end

        if bytes, do: write(base, "new", name, bytes)
        %{"path" => name, "before" => before, "new" => if(bytes, do: digest(bytes))}
      end

    %{"dir" => rel, "files" => entries, "before_revision" => revision}
  end

  def complete?(project, data) do
    data["files"] &&
      Enum.all?(data["files"], fn entry ->
        {:ok, file} = Projects.safe_path(project, entry["path"])

        case File.read(file) do
          {:ok, body} -> digest(body) == entry["new"]
          {:error, :enoent} -> is_nil(entry["new"])
          _ -> false
        end
      end)
  end

  def rollback(project, %{"files" => _} = data), do: install(project, data, "before")
  def rollback(_project, _data), do: :ok

  defp install(project, data, side, opts \\ []) do
    {:ok, base} = Projects.safe_path(project, data["dir"])
    # Publish the scene after its inputs. Every write uses rename, including rollback.
    for entry <- Enum.sort_by(data["files"], &{&1["path"] == ".clay/scene.json", &1["path"]}) do
      boundary(opts, {:publish, entry["path"]})
      {:ok, destination} = Projects.safe_path(project, entry["path"])

      if is_nil(entry[side]) do
        case File.rm(destination) do
          result when result in [:ok, {:error, :enoent}] ->
            :ok

          {:error, reason} ->
            raise File.Error, reason: reason, action: "remove", path: destination
        end
      else
        {:ok, source} = Projects.safe_path(project, Path.join([base, side, entry["path"]]))
        File.mkdir_p!(Path.dirname(destination))
        tmp = destination <> ".pick-" <> Ecto.UUID.generate()
        File.cp!(source, tmp)
        File.rename!(tmp, destination)
      end
    end

    :ok
  end

  def clean(project, %{"dir" => rel}) do
    {:ok, directory} = Projects.safe_path(project, rel)
    File.rm_rf(directory)
    :ok
  end

  def clean(_project, _data), do: :ok

  defp write(base, side, name, bytes) do
    file = Path.join([base, side, name])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, bytes)
  end

  defp boundary(opts, point) do
    if callback = opts[:boundary], do: callback.(point)
    :ok
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
