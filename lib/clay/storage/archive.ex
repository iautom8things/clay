defmodule Clay.Storage.Archive do
  @moduledoc "Deterministic tar.zst checkpoints. Untrusted archives are unpacked only in workers."

  @doc "Packs `directory` to `destination`, hashing the archive as a stream rather than in memory."
  def pack(directory, destination) do
    with :ok <- Clay.Uploads.worker_only(),
         :ok <- run("pack", directory, destination),
         {:ok, %{size: size}} <- File.stat(destination) do
      {:ok, %{path: destination, size: size, sha256: Clay.Storage.file_sha256(destination)}}
    end
  end

  def unpack(archive, directory) do
    with :ok <- Clay.Uploads.worker_only(), do: run("unpack", archive, directory)
  end

  defp run(action, source, destination) do
    script = Application.app_dir(:clay, "priv/storage/archive.py")

    case Clay.Process.cmd("python3", ["-I", script, action, source, destination],
           timeout: to_timeout(minute: 5),
           max_output: 4096
         ) do
      {_, 0} -> :ok
      {message, _} -> {:error, {:archive, String.trim(message)}}
    end
  end
end
