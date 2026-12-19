defmodule Clay.Gateway.ErrorPathsTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  alias Clay.Gateway.{Drain, HeldBody, Ledger, Provider, Upstream}

  test "a drain refuses unknown leases and overlapping drains without losing its open lease" do
    drain = start_supervised!(Drain)
    assert {:error, :unknown_stream} = Drain.settled(make_ref(), drain)
    assert {:ok, lease} = Drain.open(drain)
    task = Task.async(fn -> Drain.drain(30_000, drain) end)
    Clay.TestTasks.await_state(drain, &(&1.waiter != nil))
    assert {:error, :already_draining} = Drain.drain(30_000, drain)
    assert {:error, :already_draining} = Drain.resume(drain)
    assert :ok = Drain.settled(lease, drain)
    assert :ok = Task.await(task)
    assert :ok = Drain.resume(drain)
  end

  test "unknown payers and reservations above the session ceiling refuse before database access" do
    assert {:error, :payer_unavailable} = Provider.fetch(%{"payer" => "unknown"})

    assert {:error, :reservation_exceeded} =
             Ledger.reserve(
               %{"max_request_credits" => "1"},
               Decimal.new(2)
             )
  end

  test "an already opened body refuses upstream with an exact unknown outcome" do
    holder =
      start_supervised!(%{
        id: HeldBody,
        start: {GenServer, :start_link, [HeldBody, {%{}, self()}]}
      })

    assert {:ok, 2} = HeldBody.open(holder, %{})

    assert {:error, :upstream_unknown} =
             Upstream.run(holder, %{body: %{}}, self(), self(), fn -> :ok end)
  end
end
