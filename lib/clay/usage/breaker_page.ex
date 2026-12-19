defmodule Clay.Usage.BreakerPage do
  @moduledoc "Durable breaker notification, retried by Oban until the local alarm event is emitted."
  use Oban.Worker, queue: :default, max_attempts: 10
  require Logger
  alias Clay.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"day" => day}}) do
    {:ok, day} = Date.from_iso8601(day)

    case Repo.transaction(fn ->
           %{rows: rows} =
             Repo.query!(
               "SELECT threshold_credits, admitted_credits FROM public.usage_breaker_days WHERE day = $1 AND notified_at IS NULL FOR UPDATE",
               [day]
             )

           case rows do
             [[threshold, admitted]] ->
               Logger.error("Usage breaker tripped",
                 day: Date.to_iso8601(day),
                 threshold_credits: Decimal.to_string(threshold),
                 admitted_credits: Decimal.to_string(admitted)
               )

               :telemetry.execute([:clay, :usage, :breaker, :page], %{count: 1}, %{
                 day: day,
                 threshold_credits: threshold,
                 admitted_credits: admitted
               })

               Repo.query!(
                 "UPDATE public.usage_breaker_days SET notified_at = clock_timestamp() WHERE day = $1",
                 [day]
               )

               :ok

             [] ->
               :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
