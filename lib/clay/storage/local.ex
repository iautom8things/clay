defmodule Clay.Storage.Local do
  @moduledoc "Local object storage for development, separate from working project directories."
  @behaviour Clay.Storage

  @impl Clay.Storage
  def put(config, key, data) do
    with :ok <- File.mkdir_p(config.root),
         {:ok, path} <- path(config, key),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      temporary = path <> "." <> Ecto.UUID.generate()

      try do
        with :ok <- File.write(temporary, data), do: File.rename(temporary, path)
      after
        File.rm(temporary)
      end
    end
  end

  @impl Clay.Storage
  def put_new(config, key, data) do
    with :ok <- File.mkdir_p(config.root),
         {:ok, path} <- path(config, key),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      temporary = path <> "." <> Ecto.UUID.generate()

      try do
        with :ok <- File.write(temporary, data) do
          case File.ln(temporary, path) do
            {:error, :eexist} -> {:error, :already_exists}
            result -> result
          end
        end
      after
        File.rm(temporary)
      end
    end
  end

  @impl Clay.Storage
  def get(config, key) do
    with {:ok, path} <- path(config, key), do: File.read(path)
  end

  @impl Clay.Storage
  def head(config, key) do
    with {:ok, data} <- get(config, key) do
      digest = Clay.Storage.sha256(data)
      {:ok, %{size: byte_size(data), sha256: digest, etag: digest}}
    end
  end

  @impl Clay.Storage
  def copy(config, source, destination, expected) do
    with {:ok, data} <- get(config, source),
         true <- Clay.Storage.sha256(data) == expected.sha256 do
      put(config, destination, data)
    else
      false -> {:error, :object_changed}
      error -> error
    end
  end

  @impl Clay.Storage
  def delete(config, key) do
    with {:ok, path} <- path(config, key) do
      case File.rm(path) do
        {:error, :enoent} -> :ok
        result -> result
      end
    end
  end

  @impl Clay.Storage
  def purge_project(config, project_id) do
    with {:ok, _} <- Ecto.UUID.cast(project_id) do
      case File.lstat(config.root) do
        {:error, :enoent} ->
          :ok

        {:ok, _} ->
          with {:ok, entries} <- Clay.Retention.Files.entries(config.root) do
            Enum.reduce_while(entries, :ok, fn {key, path}, :ok ->
              if Clay.Storage.project_key?(key, project_id) do
                case File.rm(path) do
                  :ok -> {:cont, :ok}
                  {:error, :enoent} -> {:cont, :ok}
                  error -> {:halt, error}
                end
              else
                {:cont, :ok}
              end
            end)
          end

        error ->
          error
      end
    else
      _ -> {:error, :invalid_project}
    end
  end

  @impl Clay.Storage
  def presign_get(_config, _key), do: {:error, :presigning_requires_s3}

  @impl Clay.Storage
  def presign_attachment(_config, _key, _name), do: {:error, :presigning_requires_s3}

  @impl Clay.Storage
  def presign_post(_config, _key, _limit, _sha), do: {:error, :presigning_requires_s3}

  defp path(config, key) do
    with true <- Clay.Storage.valid_key?(key),
         {:ok, path} <- Clay.Projects.safe_path(config.root, key) do
      {:ok, path}
    else
      _ -> {:error, :invalid_key}
    end
  end
end
