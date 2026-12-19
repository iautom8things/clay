defmodule Mix.Tasks.Gates do
  use Mix.Task

  @shortdoc "Lists launch checks as passing, pending, or failed and tests the local fixtures"
  @moduledoc """
  Runs the Phase 0 launch suite without cloud access or a worker image.

      mix gates

  Pending checks carry their prerequisites. Network probes run against staging
  only.
  """

  @impl Mix.Task
  def run(args) do
    if Mix.env() != :test, do: Mix.raise("Run with MIX_ENV=test")

    Mix.Task.run("test", [
      "test/production",
      "--formatter",
      "ExUnit.CLIFormatter",
      "--formatter",
      "Clay.Gates.Formatter"
      | args
    ])
  end
end
