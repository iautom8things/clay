defmodule Clay.Gateway.BootstrapAdmissionTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner

  alias Clay.Gateway.BootstrapAdmission

  test "peer budgets normalize addresses, refill and bound the peer table" do
    clock = start_supervised!({Agent, fn -> 0 end})

    admission =
      start_supervised!(
        {BootstrapAdmission, name: nil, clock: fn -> Agent.get(clock, & &1) end, max_peers: 1}
      )

    for _ <- 1..12 do
      assert {:ok, lease} = BootstrapAdmission.admit("2001:0db8::1", admission)
      BootstrapAdmission.release(lease, admission)
    end

    assert {:error, :rate_limited} =
             BootstrapAdmission.admit({8193, 3512, 0, 0, 0, 0, 0, 1}, admission)

    assert {:error, :overloaded} = BootstrapAdmission.admit("2001:db8::2", admission)
    Agent.update(clock, fn _ -> to_timeout(second: 5) end)
    assert {:ok, lease} = BootstrapAdmission.admit("2001:db8::1", admission)
    BootstrapAdmission.release(lease, admission)
    assert {:error, :rate_limited} = BootstrapAdmission.admit("2001:db8::1", admission)
    Agent.update(clock, fn _ -> to_timeout(minute: 3) end)
    send(admission, :sweep)
    assert {:ok, _} = BootstrapAdmission.admit("2001:db8::2", admission)
  end

  test "an in-flight exchange blocks other peers and caller death releases its slot" do
    admission = start_supervised!({BootstrapAdmission, name: nil})
    owner = self()

    caller =
      start_supervised!(
        {Task,
         fn ->
           {:ok, lease} = BootstrapAdmission.admit("10.0.1.1", admission)
           send(owner, {:admitted, lease})

           receive do
             :finish -> :ok
           end
         end}
      )

    assert_receive {:admitted, _}
    assert {:error, :overloaded} = BootstrapAdmission.admit("10.0.1.2", admission)
    monitor = Process.monitor(caller)
    send(caller, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}
    _ = :sys.get_state(admission)
    assert {:ok, _} = BootstrapAdmission.admit("10.0.1.2", admission)
  end

  test "missing admission service fails closed" do
    assert {:error, :overloaded} =
             BootstrapAdmission.admit("127.0.0.1", :missing_bootstrap_admission)

    assert BootstrapAdmission.child_spec([]).restart == :temporary
  end
end
