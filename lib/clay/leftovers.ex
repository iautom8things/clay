defmodule Clay.Leftovers do
  @moduledoc """
  Removes what a turn's agent left in a folder it can write, before Clay
  writes there itself.
  """

  @doc """
  Removes whatever is at `path`: a file, a link (never followed) or a folder,
  including one the agent locked (`chmod 0`), which `File.rm_rf!/1` alone
  can't empty. Raises `File.Error` when it can't.
  """
  @spec remove!(Path.t()) :: :ok
  def remove!(path) do
    unlock(path)
    File.rm_rf!(path)
    :ok
  end

  # Opens every folder under `path` to its owner, as `chmod -R u+rwx` does.
  defp unlock(path) do
    with {:ok, %File.Stat{type: :directory}} <- File.lstat(path),
         :ok <- File.chmod(path, 0o700),
         {:ok, names} <- File.ls(path) do
      Enum.each(names, &unlock(Path.join(path, &1)))
    end
  end
end
