defmodule Clay.Runner.NotificationsTest do
  # shared: the application notification listener and its database connection
  use Clay.TestCase, async: false
  @moduletag area: :runner

  alias Clay.{Repo, Runner}
  alias Ecto.Adapters.SQL.Sandbox
  import Clay.RunnerFixtures

  test "committed commands and events wake subscribers through Postgres LISTEN and NOTIFY" do
    bridge =
      start_supervised!(
        {Runner.Notifications, repo: Repo, channel: "worker_commands", name: __MODULE__}
      )

    # The PubSub adapter is what forwards a broadcast to the other nodes.
    forward = {Phoenix.PubSub.PG2, :broadcast, 4}
    1 = :erlang.trace_pattern(forward, true, [])
    1 = :erlang.trace(bridge, true, [:call])
    on_exit(fn -> :erlang.trace_pattern(forward, false, []) end)

    session = Sandbox.unboxed_run(Repo, fn -> session_fixture() end)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(session) end) end)
    Runner.subscribe(session.id)
    Phoenix.PubSub.subscribe(Clay.PubSub, Runner.Notifications.topic())

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, 1} = Runner.command(session.id, "turn", %{"text" => "go"})
      assert {:ok, 1} = Runner.append(Repo, session.id, 1, "progress", %{})
    end)

    assert_receive {:runner_wakeup, "worker_commands"}, to_timeout(second: 10)
    assert_receive {:runner_wakeup, "worker_events"}, to_timeout(second: 10)

    # Consumers of every session get both too (Clay.FitClaims.Consumer).
    session_id = session.id
    assert_receive {:runner_wakeup, "worker_commands", ^session_id}, to_timeout(second: 10)
    assert_receive {:runner_wakeup, "worker_events", ^session_id}, to_timeout(second: 10)

    # Every node has its own listener, so each wakes only its own subscribers.
    ref = :erlang.trace_delivered(bridge)
    assert_receive {:trace_delivered, ^bridge, ^ref}
    refute_received {:trace, ^bridge, :call, _}
  end
end
