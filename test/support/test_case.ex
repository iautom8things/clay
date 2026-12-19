defmodule Clay.TestCase do
  @moduledoc "ExUnit case with Clay's integration tier aliases."

  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, unquote(opts)
      @before_compile Clay.TestTiers

      setup tags do
        unless tags[:async] do
          tasks = Clay.TestTasks.snapshot()
          on_exit(fn -> Clay.TestTasks.cleanup(tasks) end)
        end

        :ok
      end
    end
  end
end
