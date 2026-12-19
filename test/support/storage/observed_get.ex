defmodule Clay.Storage.ObservedGet do
  @moduledoc false
  alias Clay.{Repo, Storage}

  # Reports whether the reading process holds a connection or transaction.
  def get(%{local: local, test: test} = config, key) do
    send(test, {:storage_get, key, Repo.checked_out?(), Repo.in_transaction?()})

    if config[:missing_checkpoints] && String.starts_with?(key, "checkpoints/"),
      do: {:error, :not_found},
      else: Storage.Local.get(local, key)
  end

  def head(%{local: local}, key), do: Storage.Local.head(local, key)
  def put(%{local: local}, key, data), do: Storage.Local.put(local, key, data)

  def copy(%{local: local}, source, destination, expected),
    do: Storage.Local.copy(local, source, destination, expected)
end
