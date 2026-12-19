defmodule Clay.Gates.Case do
  @moduledoc false

  defmacro __using__(opts) do
    gate = Keyword.fetch!(opts, :gate)

    quote do
      use Clay.TestCase, async: true
      @moduletag gate: unquote(gate)

      for check <- Clay.Gates.Catalog.for_gate(unquote(gate)) do
        @gate_scenario check
        @tag gate_check: check.id,
             gate_environment: check.environment,
             plan_items: check.items,
             skip: check.pending
        test "#{check.id} #{check.title}", context do
          Clay.Gates.Scenario.verify!(@gate_scenario, context)
        end
      end

      test "every catalog check has one registered test with execution tags" do
        expected = Clay.Gates.Catalog.for_gate(unquote(gate)) |> Enum.map(& &1.id)

        tests =
          __MODULE__.__ex_unit__().tests
          |> Enum.filter(&Map.has_key?(&1.tags, :gate_check))

        assert Enum.sort(Enum.map(tests, & &1.tags.gate_check)) == Enum.sort(expected)

        for test <- tests do
          assert test.tags.gate == unquote(gate)

          assert test.tags.gate_environment in [
                   :local,
                   :docker,
                   :docker_openai,
                   :staging_only,
                   :evidence
                 ]

          assert Map.has_key?(test.tags, :plan_items)
        end
      end
    end
  end
end
