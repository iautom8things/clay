defmodule Clay.Retention.Files do
  @moduledoc false

  def entries(root), do: walk(root, "")

  def remove(root) do
    case File.lstat(root) do
      {:error, :enoent} ->
        :ok

      {:ok, _} ->
        with {:ok, path} <- Clay.Projects.safe_path(root, "."),
             {:ok, _} <- File.rm_rf(path) do
          :ok
        else
          _ -> {:error, :unsafe_project_directory}
        end

      {:error, _} = error ->
        error
    end
  end

  defp walk(root, relative) do
    with {:ok, path} <- Clay.Projects.safe_path(root, relative),
         {:ok, stat} <- File.lstat(path) do
      case stat.type do
        :regular ->
          {:ok, [{relative, path}]}

        :directory ->
          with {:ok, names} <- File.ls(path) do
            names
            |> Enum.sort()
            |> Enum.reduce_while({:ok, []}, fn name, {:ok, entries} ->
              case walk(root, Path.join(relative, name)) do
                {:ok, children} -> {:cont, {:ok, entries ++ children}}
                error -> {:halt, error}
              end
            end)
          end

        _ ->
          {:error, :unsafe_project_file}
      end
    else
      :error -> {:error, :unsafe_project_file}
      error -> error
    end
  end
end
