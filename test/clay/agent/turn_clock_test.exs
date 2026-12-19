defmodule Clay.Agent.TurnClockTest do
  use Clay.TestCase, async: true
  @moduletag area: :agent

  alias Clay.Agent.TurnClock

  @minute 60_000
  @limit 60 * @minute
  @cap 20 * @minute

  @tag spec: "agents.proposals.waits"
  test "a turn that never waited on Clay is due at its limit" do
    clock = TurnClock.new()
    refute TurnClock.due?(clock, @limit, @limit - 1, @cap)
    assert TurnClock.due?(clock, @limit, @limit, @cap)
  end

  @tag spec: "agents.proposals.waits"
  test "time inside Clay's tools moves the stop later by that much" do
    clock = TurnClock.new() |> TurnClock.enter(1 * @minute) |> TurnClock.leave(9 * @minute)

    assert TurnClock.credit(clock, @limit, @cap) == 8 * @minute
    refute TurnClock.due?(clock, @limit, @limit + 8 * @minute - 1, @cap)
    assert TurnClock.due?(clock, @limit, @limit + 8 * @minute, @cap)
  end

  @tag spec: "agents.proposals.waits"
  test "calls that overlap count once" do
    clock =
      TurnClock.new()
      |> TurnClock.enter(0)
      |> TurnClock.enter(1 * @minute)
      |> TurnClock.leave(2 * @minute)
      |> TurnClock.leave(5 * @minute)

    assert TurnClock.credit(clock, @limit, @cap) == 5 * @minute
  end

  @tag spec: "agents.proposals.waits"
  test "a call still running counts as it runs, and the cap bounds all of it" do
    clock = TurnClock.new() |> TurnClock.enter(58 * @minute)

    assert TurnClock.credit(clock, @limit, @cap) == 2 * @minute
    refute TurnClock.due?(clock, @limit, @limit + 10 * @minute, @cap)
    assert TurnClock.credit(clock, 3 * @limit, @cap) == @cap
    assert TurnClock.due?(clock, @limit, @limit + @cap, @cap)
  end

  @tag spec: "agents.proposals.waits"
  test "an end with no start changes nothing" do
    assert TurnClock.leave(TurnClock.new(), 5 * @minute) == TurnClock.new()
  end
end
