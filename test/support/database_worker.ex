defmodule Clay.Test.DatabaseWorker do
  use Oban.Worker, queue: :default

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: :ok
end
