defmodule Clay.Gateway.DrainTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gateway.Drain

  setup do
    %{drain: start_supervised!({Drain, []})}
  end

  test "deploy waits for terminal usage and committed settlement, then rejects new streams", %{
    drain: drain
  } do
    parent = self()

    stream =
      start_supervised!(
        {Task,
         fn ->
           {:ok, lease} = Drain.open(drain)
           send(parent, {:opened, lease})

           receive do
             :terminal ->
               send(parent, :ledger_committed)
               :ok = Drain.settled(lease, drain)
           end
         end}
      )

    assert_receive {:opened, _lease}

    request = :gen_server.send_request(drain, {:drain, to_timeout(second: 2)})
    assert %{draining: true, streams: streams} = Drain.status(drain)
    assert Drain.open(drain) == {:error, :draining}
    assert map_size(streams) == 1
    send(stream, :terminal)
    assert_receive :ledger_committed
    assert {:reply, :ok} = :gen_server.receive_response(request, to_timeout(second: 2))
    assert Drain.open(drain) == {:error, :draining}
    assert Drain.resume(drain) == :ok
    assert {:ok, lease} = Drain.open(drain)
    assert Drain.settled(lease, drain) == :ok
  end

  test "timeout refuses restart and restores admission without dropping the stream", %{
    drain: drain
  } do
    assert {:ok, lease} = Drain.open(drain)
    assert Drain.drain(0, drain) == {:error, :unsettled_streams}
    assert %{draining: false, streams: %{^lease => :active}} = Drain.status(drain)
    assert Drain.settled(lease, drain) == :ok
  end

  test "owner death is not counted as settlement", %{drain: drain} do
    parent = self()

    stream =
      start_supervised!(
        {Task,
         fn ->
           {:ok, lease} = Drain.open(drain)
           send(parent, {:lease, lease})
         end}
      )

    monitor = Process.monitor(stream)
    assert_receive {:lease, lease}
    assert_receive {:DOWN, ^monitor, :process, ^stream, _}
    assert Drain.drain(0, drain) == {:error, :unsettled_streams}
    assert %{streams: %{^lease => :unsettled}} = Drain.status(drain)
    assert Drain.settled(lease, drain) == :ok
    assert Drain.drain(0, drain) == :ok
  end
end
