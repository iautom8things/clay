defmodule Clay.FitClaims.Consumer do
  @moduledoc """
  Runs `Clay.FitClaims.Hosted.consume/2` on the hosted control plane, with
  the `"fit_claims"` cursors, through the shared `Clay.Runner.Consumer` loop:
  one per cluster, sessions as tasks, sweeps every 30 seconds, and an event
  that stalls, crashes or meets the deadline three times running passed over.
  The application starts it on every hosted control node. It is on only while
  `"hosted"` is on in `config :clay, :fit_claims` (`Clay.FitClaims.offered?/0`);
  off, it only records that, so each time hosted fit claims turn on, every
  session's cursor starts at its latest event and nothing written while they
  were off is read. Takes the loop's `:on`, `:deadline` and `:stall` options.
  """

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    [
      id: __MODULE__,
      consumer: "fit_claims",
      consume: &Clay.FitClaims.Hosted.consume/2,
      on: Clay.FitClaims.offered?()
    ]
    |> Keyword.merge(opts)
    |> Clay.Runner.Consumer.child_spec()
  end
end
