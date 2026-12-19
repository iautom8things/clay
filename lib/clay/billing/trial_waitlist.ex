defmodule Clay.Billing.TrialWaitlist do
  @moduledoc "Starts waitlisted trials when the monthly ceiling has room."
  use Oban.Worker, queue: :default, max_attempts: 3

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, _started} <- Clay.Repo.transact(fn -> {:ok, Clay.Billing.Trials.promote()} end),
         do: :ok
  end
end
