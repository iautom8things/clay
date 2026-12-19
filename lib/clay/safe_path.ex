defmodule Clay.SafePath do
  @moduledoc false

  def real_directory(path) when is_binary(path), do: real_directory(Path.expand(path), 40)
  def real_directory(_path), do: :error

  def resolve(dir, path) when is_binary(dir) and is_binary(path) do
    root = Path.expand(dir)

    with {:ok, parent} <- real_directory(Path.dirname(root), 40),
         real_root = Path.join(parent, Path.basename(root)),
         {:ok, %{type: :directory}} <- File.lstat(real_root, [:raw]),
         {:ok, relative} <- relative(path, root, real_root) do
      walk(real_root, real_root, Path.split(relative))
    else
      _ -> :error
    end
  end

  def resolve(_dir, _path), do: :error

  @doc """
  Resolves a relative `path` under a `root` that `resolve/2` already returned,
  without resolving the root's ancestors again.
  """
  def resolve_under(root, path) when is_binary(root) and is_binary(path) do
    case Path.type(path) do
      :relative -> walk(root, root, Path.split(path))
      _ -> :error
    end
  end

  @rmtree """
  import os, shutil, stat, sys
  if not shutil.rmtree.avoids_symlink_attacks:
      sys.exit("This Python's shutil.rmtree can follow a link, so nothing was deleted")
  path = sys.argv[1]
  parent = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY)
  try:
      shutil.rmtree(path)
  except OSError as error:
      print(error.strerror or str(error))
  try:
      left = os.lstat(os.path.basename(path), dir_fd=parent)
  except FileNotFoundError:
      sys.exit(0)
  sys.exit(3 if stat.S_ISLNK(left.st_mode) else 4)
  """

  @doc """
  Deletes `path` and everything under it, never following a symlink, even one swapped in
  for a subfolder while the delete runs, and fails when anything is left. A symlink made at
  `path` once the folder is gone answers `{:error, :link}`. Links on the way to `path` are
  followed, so resolve it first. `File.rm_rf/1` lists a folder by path after checking it,
  and macOS `find -delete` and `rm -rf` follow a swapped subfolder too. Python's
  `shutil.rmtree` opens each subfolder from its parent's descriptor and checks it is the
  folder it listed. It refuses to run on a Python whose `rmtree` can't do that. Python
  checks what is left before it exits, so a link made after that doesn't count.
  """
  @spec rm_rf(Path.t()) :: :ok | {:error, :link | String.t()}
  def rm_rf(path) when is_binary(path) do
    path = Path.expand(path)

    case File.lstat(path, [:raw]) do
      {:ok, %{type: :directory}} ->
        case System.cmd(python(), ["-I", "-c", @rmtree, path], stderr_to_stdout: true) do
          {_out, 0} -> :ok
          {_out, 3} -> {:error, :link}
          {out, _status} -> {:error, failure(out)}
        end

      {:ok, _} ->
        with {:error, reason} <- File.rm(path), do: {:error, format(reason)}

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, format(reason)}
    end
  end

  defp python,
    do: System.find_executable("python3") || raise("Python 3 is required to delete folders")

  defp format(reason), do: reason |> :file.format_error() |> List.to_string()

  # Python's last line names the cause. With none, the delete finished and a writer put a
  # folder or file back at the path.
  defp failure(out), do: out |> String.split("\n", trim: true) |> List.last("Directory not empty")

  defp relative(path, root, real_root) do
    case Path.type(path) do
      :relative -> {:ok, path}
      :absolute -> strip_root(path, root) || strip_root(path, real_root) || :error
      _ -> :error
    end
  end

  defp strip_root(path, root) do
    cond do
      path == root ->
        {:ok, ""}

      String.starts_with?(path, root <> "/") ->
        {:ok, String.replace_prefix(path, root <> "/", "")}

      true ->
        nil
    end
  end

  defp walk(_root, path, []), do: {:ok, path}
  defp walk(root, path, ["." | rest]), do: walk(root, path, rest)
  defp walk(root, root, [".." | _rest]), do: :error
  defp walk(root, path, [".." | rest]), do: walk(root, Path.dirname(path), rest)

  defp walk(root, path, [part | rest]) do
    next = Path.join(path, part)

    case File.lstat(next, [:raw]) do
      {:ok, %{type: :directory}} -> walk(root, next, rest)
      {:ok, %{type: :regular}} when rest == [] -> {:ok, next}
      {:error, :enoent} -> walk(root, next, rest)
      _ -> :error
    end
  end

  # Ancestors of the trusted root can contain OS aliases such as macOS's /var.
  defp real_directory("/", _links), do: {:ok, "/"}
  defp real_directory(_path, 0), do: :error

  defp real_directory(path, links) do
    with {:ok, parent} <- real_directory(Path.dirname(path), links) do
      current = Path.join(parent, Path.basename(path))

      case File.lstat(current, [:raw]) do
        {:ok, %{type: :directory}} ->
          {:ok, current}

        {:ok, %{type: :symlink}} ->
          with {:ok, target} <- File.read_link(current) do
            real_directory(Path.expand(target, parent), links - 1)
          end

        _ ->
          :error
      end
    end
  end
end
