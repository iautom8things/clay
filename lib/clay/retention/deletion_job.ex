defmodule Clay.Retention.DeletionJob do
  @moduledoc "Retryable account purges. Storage failures never report successful erasure."
  use Oban.Worker,
    queue: :default,
    max_attempts: 720,
    unique: [
      period: :infinity,
      keys: [:tenant_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => id}}) do
    case Clay.Retention.purge(id) do
      {:ok, :deleted} ->
        :ok

      {:ok, {:pending, after_at}} ->
        {:snooze, max(DateTime.diff(after_at, DateTime.utc_now()), 1)}

      {:error, _} ->
        {:error, :account_purge_failed}
    end
  end

  @impl Oban.Worker
  def backoff(_job), do: to_timeout(hour: 1) |> div(1000)
end
