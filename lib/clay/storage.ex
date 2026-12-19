defmodule Clay.Storage do
  @moduledoc "Object storage contract. Callers authorize project access before invoking a backend."

  @type config :: map()
  @type metadata :: %{size: non_neg_integer(), sha256: String.t(), etag: String.t()}
  @callback put(config(), String.t(), binary()) :: :ok | {:error, term()}
  @callback put_new(config(), String.t(), binary()) :: :ok | {:error, term()}
  @callback get(config(), String.t()) :: {:ok, binary()} | {:error, term()}
  @callback head(config(), String.t()) :: {:ok, metadata()} | {:error, term()}
  @callback copy(config(), String.t(), String.t(), metadata()) :: :ok | {:error, term()}
  @callback delete(config(), String.t()) :: :ok | {:error, term()}
  @callback purge_project(config(), Ecto.UUID.t()) :: :ok | {:error, term()}
  @callback presign_get(config(), String.t()) :: {:ok, String.t()} | {:error, term()}
  @callback presign_attachment(config(), String.t(), String.t()) ::
              {:ok, String.t()} | {:error, term()}
  @callback presign_post(config(), String.t(), pos_integer(), String.t()) ::
              {:ok, map()} | {:error, term()}

  def backend do
    Application.get_env(:clay, :project_storage) ||
      {Clay.Storage.Local, %{root: Path.join(Clay.Projects.workspace(), ".clay-storage")}}
  end

  def call({module, config}, operation, args), do: apply(module, operation, [config | args])

  def sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @doc "The lowercase hex SHA-256 of the file at `path`, read in 1 MiB chunks."
  def file_sha256(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  def valid_key?(key) when is_binary(key) do
    Regex.match?(~r/\A[a-zA-Z0-9_.\/-]+\z/, key) and
      not String.starts_with?(key, "/") and
      Enum.all?(String.split(key, "/"), &(&1 not in ["", ".", ".."]))
  end

  def valid_key?(_), do: false

  def project_key?(key, project_id) do
    case String.split(key, "/") do
      ["checkpoints", ^project_id | _] -> true
      ["downloads", ^project_id | _] -> true
      ["staging", ^project_id, _object] -> true
      ["staging", _session, ^project_id, _lease, _object] -> true
      _ -> false
    end
  end
end
