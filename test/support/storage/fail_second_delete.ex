defmodule Clay.Storage.FailSecondDelete do
  @moduledoc false
  @behaviour Clay.Storage
  alias Clay.Storage.S3

  @impl Clay.Storage
  def put(config, key, data), do: S3.put(config.s3, key, data)

  @impl Clay.Storage
  def put_new(config, key, data), do: S3.put_new(config.s3, key, data)

  @impl Clay.Storage
  def get(config, key), do: S3.get(config.s3, key)

  @impl Clay.Storage
  def head(config, key), do: S3.head(config.s3, key)

  @impl Clay.Storage
  def copy(config, source, destination, metadata),
    do: S3.copy(config.s3, source, destination, metadata)

  @impl Clay.Storage
  def delete(config, key) do
    count = Agent.get_and_update(config.counter, &{&1 + 1, &1 + 1})
    if count == 2, do: {:error, :delete_failed}, else: S3.delete(config.s3, key)
  end

  @impl Clay.Storage
  def purge_project(config, project_id), do: S3.purge_project(config.s3, project_id)

  @impl Clay.Storage
  def presign_get(config, key), do: S3.presign_get(config.s3, key)

  @impl Clay.Storage
  def presign_attachment(config, key, name), do: S3.presign_attachment(config.s3, key, name)

  @impl Clay.Storage
  def presign_post(config, key, limit, sha), do: S3.presign_post(config.s3, key, limit, sha)
end
