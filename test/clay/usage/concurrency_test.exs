defmodule Clay.Usage.ConcurrencyTest do
  # shared: committed ledger transactions accessed through unboxed connections
  use Clay.TestCase, async: false
  @moduletag area: :runner
  use ExUnitProperties
  alias Clay.Accounts.Tenant
  alias Clay.{Repo, Usage}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :integration
  # A property commits over a thousand transactions one at a time, since reserve, settle and
  # release lock the account until commit, and CI runners have taken over 80 ms for each.
  @moduletag timeout: to_timeout(minute: 10)

  property "committed concurrent holds never overdraw the spendable balance" do
    check all(
            initial <- integer(1..60),
            requests <- list_of(integer(1..30), min_length: 6, max_length: 16),
            max_runs: 10
          ) do
      with_account(initial, fn tenant ->
        session = Ecto.UUID.generate()
        reservations = Enum.map(requests, &{Ecto.UUID.generate(), &1})

        results =
          concurrent(reservations, fn {id, amount} ->
            {id, amount, Usage.reserve(tenant, session, id, amount)}
          end)

        successful = Enum.filter(results, fn {_, _, result} -> match?({:ok, _}, result) end)
        held = Enum.sum(Enum.map(successful, fn {_, amount, _} -> amount end))
        assert held <= initial
        assert Decimal.equal?(Usage.balance(tenant), initial - held)
        assert Decimal.compare(Usage.balance(tenant), 0) != :lt

        Enum.each(results, fn
          {_, _, {:error, reason}} -> assert reason in [:insufficient_credits, :session_ceiling]
          {id, amount, {:ok, _}} -> assert {:ok, _} = Usage.reserve(tenant, session, id, amount)
        end)

        concurrent(successful, fn {id, _, _} -> assert {:ok, _} = Usage.release(tenant, id) end)
        assert Decimal.equal?(Usage.balance(tenant), initial)
      end)
    end
  end

  property "concurrent reservation, settlement and release conserve credits" do
    check all(
            initial <- integer(1..60),
            operations <-
              list_of(tuple({integer(1..20), integer(0..100), boolean()}),
                min_length: 6,
                max_length: 16
              ),
            max_runs: 10
          ) do
      with_account(initial, fn tenant ->
        session = Ecto.UUID.generate()

        spent =
          concurrent(operations, fn {amount, percentage, release?} ->
            id = Ecto.UUID.generate()

            case Usage.reserve(tenant, session, id, amount) do
              {:ok, _} ->
                actual = Decimal.div(Decimal.new(amount * percentage), 100)

                if release? do
                  assert {:ok, _} = Usage.release(tenant, id)
                  assert {:ok, _} = Usage.release(tenant, id)
                  Decimal.new(0)
                else
                  assert {:ok, _} = Usage.settle(tenant, id, actual, provider_request_id: id)
                  assert {:ok, _} = Usage.settle(tenant, id, actual, provider_request_id: id)
                  actual
                end

              {:error, reason} ->
                assert reason in [:insufficient_credits, :session_ceiling]
                Decimal.new(0)
            end
          end)
          |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

        assert Decimal.compare(spent, initial) != :gt
        assert Decimal.equal?(Usage.balance(tenant), Decimal.sub(initial, spent))
        assert Decimal.compare(Usage.balance(tenant), 0) != :lt
      end)
    end
  end

  test "two concurrent consumers cannot reserve the same last credit" do
    with_account(1, fn tenant ->
      session = Ecto.UUID.generate()

      results =
        concurrent(1..10, fn _ -> Usage.reserve(tenant, session, Ecto.UUID.generate(), 1) end)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :insufficient_credits})) == 9
      assert Decimal.equal?(Usage.balance(tenant), 0)
    end)
  end

  defp concurrent(items, fun) do
    items
    |> Task.async_stream(fn item -> Sandbox.unboxed_run(Repo, fn -> fun.(item) end) end,
      max_concurrency: 8,
      timeout: to_timeout(second: 15)
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp with_account(initial, fun) do
    tenant = Ecto.UUID.generate()

    %{rows: original_days} =
      Sandbox.unboxed_run(Repo, fn -> Repo.query!("SELECT day FROM usage_breaker_days") end)

    # ExUnit kills a timed-out test, so its after blocks never run, but on_exit still does.
    # Every run keeps its own callback, so a run whose after block raised is still cleaned up.
    on_exit(fn -> delete_account(tenant, original_days) end)

    try do
      Sandbox.unboxed_run(Repo, fn -> Repo.transact(fn -> open_account(tenant, initial) end) end)

      Sandbox.unboxed_run(Repo, fn -> fun.(tenant) end)
    after
      delete_account(tenant, original_days)
    end
  end

  defp open_account(tenant, initial) do
    # The race owns this tenant id before setup commits; registration generates a different id.
    Repo.insert!(%Tenant{id: tenant})
    now = DateTime.utc_now()

    assert {:ok, _} =
             Usage.configure_account(
               tenant,
               :credits,
               DateTime.add(now, -60, :second),
               DateTime.shift(now, month: 1)
             )

    assert {:ok, _} = Usage.top_up(tenant, :starter, "pack")
    spend_down(tenant, 100 - initial)
    {:ok, tenant}
  end

  defp delete_account(tenant, original_days) do
    encoded = Ecto.UUID.dump!(tenant)

    Sandbox.unboxed_run(Repo, fn ->
      Repo.transact(fn ->
        # A killed test can leave a statement running. Claiming the tenant id waits out the
        # setup transaction and locking the account waits out reserve, settle and release,
        # so nothing they commit lands after these deletes.
        Repo.insert!(%Tenant{id: tenant}, on_conflict: :nothing)

        Repo.query!("SELECT 1 FROM usage_accounts WHERE tenant_id = $1 FOR UPDATE", [encoded])

        Repo.query!("DELETE FROM public.ledger_entries WHERE tenant_id = $1", [encoded])

        Repo.query!(
          "DELETE FROM public.usage_allocations WHERE reservation_id IN (SELECT id FROM public.usage_reservations WHERE tenant_id = $1)",
          [encoded]
        )

        for table <-
              ~w(usage_reservations usage_sessions usage_resources usage_grants usage_accounts) do
          Repo.query!("DELETE FROM public.#{table} WHERE tenant_id = $1", [encoded])
        end

        Repo.query!("DELETE FROM public.tenants WHERE id = $1", [encoded])
        %{rows: days} = Repo.query!("SELECT day FROM usage_breaker_days")

        for [day] <- days -- original_days do
          Repo.query!(
            "DELETE FROM public.oban_jobs WHERE worker = 'Clay.Usage.BreakerPage' AND args->>'day' = $1",
            [Date.to_iso8601(day)]
          )

          Repo.query!("DELETE FROM public.usage_breaker_days WHERE day = $1", [day])
        end

        {:ok, tenant}
      end)
    end)
  end

  defp spend_down(_tenant, 0), do: :ok

  defp spend_down(tenant, amount) do
    session = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    cost = min(amount, 75)
    assert {:ok, _} = Usage.reserve(tenant, session, id, cost)
    assert {:ok, _} = Usage.settle(tenant, id, cost)
    assert {:ok, :closed} = Usage.close_session(tenant, session)
    spend_down(tenant, amount - cost)
  end
end
