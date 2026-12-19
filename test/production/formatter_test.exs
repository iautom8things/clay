defmodule Clay.Gates.FormatterTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  import ExUnit.CaptureIO

  test "report distinguishes a passing gate, pending reason, exclusion and failure" do
    output =
      capture_io(fn ->
        formatter = start_supervised!(Clay.Gates.Formatter)
        Process.group_leader(formatter, Process.group_leader())

        for {id, state} <- [
              {"G2.pass", nil},
              {"G2.pending", {:skipped, "staging only"}},
              {"G2.excluded", {:excluded, "filter"}},
              {"G2.failed", {:failed, []}}
            ] do
          test = %ExUnit.Test{
            name: :"test report example",
            module: __MODULE__,
            tags: %{gate_check: id},
            state: state
          }

          GenServer.cast(formatter, {:test_finished, test})
        end

        GenServer.cast(formatter, {:suite_finished, %{}})
        _ = :sys.get_state(formatter)
      end)

    assert output =~ "G2.pass PASS"
    assert output =~ "G2.pending PENDING test report example | staging only"
    assert output =~ "G2.excluded EXCLUDED"
    assert output =~ "G2.failed FAIL"
    assert output =~ ~s("PENDING" => 1)
  end
end
