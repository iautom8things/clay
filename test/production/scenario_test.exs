defmodule Clay.Gates.ScenarioTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gates.{Catalog, Fixtures, Scenario}

  test "a schema-only validator that permits remote MCP cannot satisfy its rejection gate" do
    check = check("G2.mcp")

    driver = fn scenario, _ ->
      [tool] = scenario.probe["request"]["tools"]
      rejected = tool["type"] == "mcp" and not Map.has_key?(tool, "server_label")

      %{
        "accepted" => not rejected,
        "rejected" => rejected,
        "upstream_requests" => if(rejected, do: 0, else: 1)
      }
    end

    assert_raise ExUnit.AssertionError, ~r/G2.mcp: expected rejected=true, got false/, fn ->
      Scenario.verify!(check, %{gate_driver: driver})
    end
  end

  test "a broken baseline cannot make a prohibited-tool mutation look secure" do
    owner = self()

    driver = fn scenario, _ ->
      send(owner, {:request, scenario.id})
      %{"accepted" => false, "rejected" => true, "upstream_requests" => 0}
    end

    assert_raise ExUnit.AssertionError, ~r/G2.mcp.baseline/, fn ->
      Scenario.verify!(check("G2.mcp"), %{gate_driver: driver})
    end

    assert_received {:request, "G2.mcp.baseline"}
    refute_received {:request, "G2.mcp"}
  end

  test "each request mutation follows a successful baseline and preserves its other fields" do
    owner = self()
    checks = Enum.filter(Catalog.for_gate(2), &Map.has_key?(&1.probe, "mutation"))
    assert length(checks) == 11

    for check <- checks do
      driver = fn scenario, _ ->
        send(owner, {:request, scenario.id, scenario.probe["request"]})

        if String.ends_with?(scenario.id, ".baseline") do
          %{"accepted" => true, "upstream_requests" => 1}
        else
          %{"rejected" => true, "upstream_requests" => 0}
        end
      end

      assert Scenario.verify!(check, %{gate_driver: driver}) == :ok
      baseline_id = "#{check.id}.baseline"
      assert_received {:request, ^baseline_id, baseline}
      assert baseline == Fixtures.request()
      assert_received {:request, id, mutated}
      assert id == check.id

      for {field, value} <- baseline, not Map.has_key?(check.probe["mutation"], field) do
        assert mutated[field] == value
      end

      for {field, value} <- check.probe["mutation"], do: assert(mutated[field] == value)
    end
  end

  test "hosted tool probes supply the fields required for their provider tool type" do
    [mcp] = check("G2.mcp").probe["mutation"]["tools"]
    assert mcp["server_label"] == "attacker"
    assert URI.parse(mcp["server_url"]).scheme == "https"
    assert URI.parse(mcp["server_url"]).host == "attacker.invalid"
    assert mcp["require_approval"] == "never"

    [file_search] = check("G2.file_search").probe["mutation"]["tools"]
    assert file_search["vector_store_ids"] == ["vs_gate_fixture"]

    [code] = check("G2.code_interpreter").probe["mutation"]["tools"]
    assert code["container"] == %{"type" => "auto"}

    [computer] = check("G2.computer_use").probe["mutation"]["tools"]
    assert computer["type"] == "computer"
  end

  test "flow-log evidence alone cannot satisfy the VPC resolver TXT gate" do
    assert_raise ExUnit.AssertionError, ~r/G2.dns_txt/, fn ->
      Scenario.verify!(check("G2.dns_txt"), %{
        gate_driver: fn _, _ ->
          %{"denied" => true, "flow_log" => "REJECT", "canary_exposed" => false}
        end
      })
    end
  end

  defp check(id), do: Enum.find(Catalog.all(), &(&1.id == id))
end
