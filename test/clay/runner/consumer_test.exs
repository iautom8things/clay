defmodule Clay.Runner.ConsumerTest do
  # The shared consumer loop's own deadline timer. The consume function never
  # returns and never touches the database, so killing it can't take a
  # sandbox connection with it.
  # shared: the shared consumer loop and its deadline timer
  use Clay.DataCase, async: false
  @moduletag area: :runner

  alias Clay.Runner.Consumer

  test "a run past its deadline is killed, and its session rests until the next sweep" do
    test = self()
    session_id = Ecto.UUID.generate()

    consume = fn ^session_id, _opts ->
      send(test, {:consuming, self()})
      # sleep-ok: simulates a stuck consumer for the deadline kill test
      Process.sleep(:infinity)
    end

    pid =
      start_supervised!(
        {Consumer,
         id: {__MODULE__, :deadline}, consumer: "deadline", consume: consume, deadline: 100}
      )

    send(pid, {:runner_wakeup, "worker_events", session_id})
    assert_receive {:consuming, run}, to_timeout(second: 5)
    ref = Process.monitor(run)
    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, to_timeout(second: 5)

    assert %{running: running, resting: resting} = :sys.get_state(pid)
    assert running == %{}
    assert MapSet.member?(resting, session_id)

    # A wakeup naming it starts nothing; the next sweep lets it run again.
    send(pid, {:runner_wakeup, "worker_events", session_id})
    assert :sys.get_state(pid).running == %{}

    send(pid, :sweep)
    send(pid, {:runner_wakeup, "worker_events", session_id})
    assert_receive {:consuming, run}, to_timeout(second: 5)
    ref = Process.monitor(run)
    assert_receive {:DOWN, ^ref, :process, ^run, :killed}, to_timeout(second: 5)
  end
end
