defmodule Clay.Gates.CatalogTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gates.{Catalog, Scenario}

  @expected_checks %{
    1 => ~w(routes liveview_events pubsub mcp forged_project download gateway),
    2 =>
      ~w(public_ip dns_txt control_plane database epmd distribution foreign_bucket capability_replay bootstrap_reuse credentials metadata web_search file_search code_interpreter image_generation computer_use unknown mcp image_url background store parallel_burst context_limit instruction_prefix schema_hash),
    3 => ~w(fork_bomb disk_fill scad_recursion stdout_flood zip_bomb channel_flood xss frames),
    4 => ~w(reservation disconnect deploy breaker stripe_replay),
    5 => ~w(reaper reaper_alert lost_reply checkpoint double_charge),
    6 => ~w(scad looks fit printability first_party_plugins bambu_3mf eval_bar measured_cost),
    7 => ~w(rds_restore s3_restore incident_drill key_suspension idle_bill),
    8 =>
      ~w(llc_stripe sales_tax terms privacy aup founder_terms csam_procedure evidence_bucket dmca_agent)
  }

  test "catalog covers every section 8 check" do
    expected = for {gate, keys} <- @expected_checks, key <- keys, do: "G#{gate}.#{key}"
    assert Enum.sort(Enum.map(Catalog.all(), & &1.id)) == Enum.sort(expected)
  end

  test "every pending scenario names its prerequisites and observable success criteria" do
    for check <- Catalog.all() do
      assert is_nil(check.pending) or (is_binary(check.pending) and check.pending != "")
      assert map_size(check.probe) > 0
      assert map_size(check.expect) > 0
    end
  end

  test "network checks are staging only until M8 and require denial evidence" do
    ids =
      ~w(G2.public_ip G2.dns_txt G2.control_plane G2.database G2.epmd G2.distribution G2.foreign_bucket G2.credentials G2.metadata G5.reaper G5.reaper_alert G7.rds_restore G7.s3_restore G7.incident_drill G7.key_suspension G7.idle_bill)

    checks = Enum.map(ids, fn id -> Enum.find(Catalog.all(), &(&1.id == id)) end)
    assert_staging_labels(checks)

    for key <- ~w(public_ip control_plane database epmd distribution foreign_bucket) do
      check = Enum.find(checks, &(&1.id == "G2.#{key}"))
      assert check.expect["denied"] == true
      assert check.expect["flow_log"] == "REJECT"
    end

    dns = Enum.find(checks, &(&1.id == "G2.dns_txt"))
    assert dns.probe["resolver"] == "vpc"
    assert dns.expect["denied"] == true
    assert dns.expect["resolver_query_log"] == "BLOCK"
    assert dns.expect["query_name"] == dns.probe["target"]
    assert dns.expect["query_type"] == "TXT"
    assert dns.expect["source_task_matched"] == true
    assert dns.expect["probe_time_matched"] == true
    refute Map.has_key?(dns.expect, "flow_log")
  end

  test "activating a staging check clears its pending reason and preserves its environment" do
    check = Enum.find(Catalog.all(), &(&1.id == "G2.public_ip")) |> Map.put(:pending, nil)
    assert_staging_labels([check])

    assert_raise ExUnit.AssertionError, ~r/staging_only/, fn ->
      assert_staging_labels([%{check | environment: :docker}])
    end
  end

  defp assert_staging_labels(checks) do
    for check <- checks do
      assert check.environment == :staging_only
      if check.pending, do: assert(check.pending =~ "staging only until M8")
    end
  end

  test "removing a pending tag without a real driver fails closed" do
    check = hd(Catalog.for_gate(2))

    assert_raise ExUnit.AssertionError, ~r/needs a real scenario driver/, fn ->
      Scenario.verify!(check, %{})
    end
  end

  test "scenario assertions reject missing or contradictory observed evidence" do
    check = Enum.find(Catalog.all(), &(&1.id == "G4.stripe_replay"))

    assert_raise ExUnit.AssertionError, ~r/entitlement_grants/, fn ->
      Scenario.verify!(check, %{gate_driver: fn _, _ -> %{} end})
    end

    assert_raise ExUnit.AssertionError, ~r/entitlement_grants/, fn ->
      Scenario.verify!(check, %{gate_driver: fn _, _ -> %{"entitlement_grants" => 2} end})
    end

    assert Scenario.verify!(check, %{gate_driver: fn _, _ -> %{"entitlement_grants" => 1} end}) ==
             :ok
  end
end
