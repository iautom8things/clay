defmodule Clay.Gateway.SettlementTest do
  # shared: usage.reserve updates the shared usage_breaker_days row.
  use Clay.DataCase, async: false
  @moduletag area: :runner
  import Clay.AccountsFixtures
  alias Clay.Gateway.Drain
  alias Clay.Usage

  test "an open upstream lease holds deploy until terminal usage settles the ledger once" do
    drain = start_supervised!({Drain, []})
    tenant = user_fixture().tenant_id
    # Begun a minute ago: the ledger reads Postgres's clock, which may trail this one.
    start = DateTime.add(DateTime.utc_now(), -1, :minute)

    assert {:ok, _} =
             Usage.configure_account(tenant, :credits, start, DateTime.shift(start, month: 1))

    assert {:ok, _} = Usage.top_up(tenant, :starter, "deploy-fixture")
    reservation = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), reservation, 20)
    parent = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           {:ok, lease} = Drain.open(drain)
           send(parent, :upstream_open)

           receive do
             :client_disconnected -> send(parent, :still_draining_upstream)
           end

           receive do
             :terminal_usage ->
               {:ok, _} =
                 Usage.settle(tenant, reservation, 2, provider_request_id: "deploy-provider")

               {:ok, _} =
                 Usage.settle(tenant, reservation, 2, provider_request_id: "deploy-provider")

               :ok = Drain.settled(lease, drain)
           end
         end}
      )

    assert_receive :upstream_open
    send(owner, :client_disconnected)
    assert_receive :still_draining_upstream
    request = :gen_server.send_request(drain, {:drain, to_timeout(second: 5)})
    assert %{draining: true, streams: streams} = Drain.status(drain)
    assert map_size(streams) == 1
    assert Decimal.equal?(Usage.balance(tenant), 80)
    send(owner, :terminal_usage)
    assert {:reply, :ok} = :gen_server.receive_response(request, to_timeout(second: 5))
    assert Decimal.equal?(Usage.balance(tenant), 98)
    assert Enum.count(Usage.entries(tenant), &(&1["kind"] == "settle")) == 1
  end
end
