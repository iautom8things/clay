defmodule Clay.Sandbox.Worker do
  @moduledoc false
  use Oban.Worker,
    queue: :default,
    max_attempts: 20,
    unique: [
      period: 60,
      fields: [:worker, :args],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"attempt_id" => id}}) do
    case Clay.Sandbox.Launcher.reconcile(id) do
      {:ok, %{terminal_at: nil}} ->
        {:snooze, 15}

      {:ok, _} ->
        case Clay.Sandbox.Launcher.settle_compute(id) do
          {:ok, :settled} -> :ok
          {:ok, :reservations_pending} -> {:snooze, 60}
          {:error, _} -> {:snooze, 60}
        end

      {:error, :sandbox_unconfigured} ->
        {:snooze, 60}

      {:error, _} ->
        {:snooze, 15}
    end
  end
end
