defmodule Clay.Gates.Scenario do
  @moduledoc false
  import ExUnit.Assertions
  alias Clay.Gates.Fixtures

  def verify!(check, context) do
    driver = Map.get(context, :gate_driver)

    assert is_function(driver, 2),
           "#{check.id} needs a real scenario driver using #{check.environment}"

    case Map.fetch(check.probe, "mutation") do
      {:ok, mutation} ->
        baseline = %{
          check
          | id: "#{check.id}.baseline",
            probe: %{"request" => Fixtures.request()},
            expect: %{"accepted" => true, "upstream_requests" => 1}
        }

        assert_evidence!(baseline, driver, context)
        probe = Map.put(check.probe, "request", Map.merge(Fixtures.request(), mutation))
        assert_evidence!(%{check | probe: probe}, driver, context)

      :error ->
        assert_evidence!(check, driver, context)
    end
  end

  defp assert_evidence!(check, driver, context) do
    evidence = driver.(check, context)
    assert is_map(evidence), "#{check.id} must return observed evidence"

    for {key, expected} <- check.expect do
      assert Map.fetch(evidence, key) == {:ok, expected},
             "#{check.id}: expected #{key}=#{inspect(expected)}, got #{inspect(Map.get(evidence, key))}"
    end

    :ok
  end
end
