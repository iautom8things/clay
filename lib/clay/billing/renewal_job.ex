defmodule Clay.Billing.RenewalJob do
  @moduledoc "Retries founder renewal alignment separately from account sign-in."
  use Oban.Worker,
    queue: :default,
    max_attempts: 20,
    unique: [
      period: :infinity,
      keys: [:subscription_id],
      states: [:available, :scheduled, :retryable]
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"subscription_id" => id}}) do
    case Clay.Billing.FounderTerms.sync_renewal(id) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
