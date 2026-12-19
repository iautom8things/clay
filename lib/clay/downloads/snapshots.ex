defmodule Clay.Downloads.Snapshots do
  @moduledoc "Create-once download objects with durable quota claims before storage writes."

  alias Clay.{Storage, Usage}

  def publish(backend, project, data) do
    sha = Storage.sha256(data)
    size = byte_size(data)
    key = "downloads/#{project.id}/#{sha}"

    case verify(backend, key, size, sha) do
      :ok -> {:ok, key}
      {:error, :not_found} -> create(backend, project, key, data, size, sha)
      error -> error
    end
  end

  defp create(backend, project, key, data, size, sha) do
    with {:ok, claim} <- Usage.claim_storage(project.tenant_id, key, size),
         :ok <- write(backend, key, data, claim),
         :ok <- verify(backend, key, size, sha) do
      {:ok, key}
    end
  end

  defp write(backend, key, data, :new) do
    case Storage.call(backend, :put_new, [key, data]) do
      {:error, :already_exists} -> :ok
      result -> result
    end
  end

  defp write(_backend, _key, _data, :existing), do: :ok

  defp verify(backend, key, size, sha) do
    case Storage.call(backend, :head, [key]) do
      {:ok, %{size: ^size, sha256: ^sha}} -> :ok
      {:ok, _} -> {:error, :object_changed}
      error -> error
    end
  end
end
