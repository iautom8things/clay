defmodule Clay.Storage.PruneWorker do
  @moduledoc false
  use Oban.Worker, queue: :default, max_attempts: 5
  import Ecto.Query
  alias Clay.{Repo, Storage}
  alias Clay.Projects.Record
  alias Clay.Storage.Checkpoints

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => id}}) do
    case Checkpoints.prune(%Record{id: id}, Storage.backend()) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def perform(%Oban.Job{args: args}) when map_size(args) == 0 do
    Repo.all(from p in Record, where: not is_nil(p.checkpoint_sha256), select: p.id)
    |> Enum.map(&new(%{project_id: &1}))
    |> Oban.insert_all()

    :ok
  end
end
