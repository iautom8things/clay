defmodule Clay.Billing.TrialSignals do
  @moduledoc "Forgets trial IP and device hashes once they no longer count as risk signals."
  use Oban.Worker, queue: :default, max_attempts: 3

  @impl Oban.Worker
  def perform(_job) do
    Clay.Billing.Trials.forget_signals()
    :ok
  end
end
