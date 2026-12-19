defmodule Clay.UsageTest do
  # shared: every reserve updates the shared usage_breaker_days row.
  use Clay.DataCase, async: false
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo
  import Clay.AccountsFixtures
  import ExUnit.CaptureLog
  alias Clay.Usage

  defp account(plan \\ :pro) do
    user = user_fixture()
    now = DateTime.utc_now()
    start = DateTime.add(now, -60, :second)
    finish = DateTime.shift(start, month: 1)
    {:ok, account} = Usage.configure_account(user.tenant_id, plan, start, finish)
    {user.tenant_id, account}
  end

  defp grant_pro(tenant, account) do
    assert {:ok, _} =
             Usage.grant(
               tenant,
               :allowance,
               750,
               "monthly",
               account.period_start,
               account.period_end
             )

    assert {:ok, _} =
             Usage.grant(
               tenant,
               :fit,
               50,
               "monthly-fit",
               account.period_start,
               account.period_end
             )
  end

  test "credits meter cost exactly, including tiny and sandbox-only work" do
    assert Decimal.equal?(Usage.credits_for_cost("3.00"), 75)
    assert Decimal.equal?(Usage.credits_for_cost("0.04"), 1)
    assert Decimal.equal?(Usage.credits_for_cost("0.00000000001"), Decimal.new("0.000000001"))
    {tenant, _} = account(:credits)
    assert {:ok, _} = Usage.top_up(tenant, :starter, "starter")
    id = Ecto.UUID.generate()
    cost = Usage.credits_for_cost("0.09874")
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), id, cost, sandbox_seconds: 3600)
    assert {:ok, _} = Usage.settle(tenant, id, cost, sandbox_seconds: 3600)
    assert Decimal.equal?(Usage.balance(tenant), Decimal.sub(100, cost))
  end

  test "monthly credits are spent before packs; fit balances remain separate" do
    {tenant, account} = account()
    assert {:ok, _} = Usage.top_up(tenant, :starter, "pack", account.period_start)
    grant_pro(tenant, account)
    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), id, 70)
    assert Decimal.equal?(Usage.balance(tenant), 780)
    assert Decimal.equal?(Usage.balance(tenant, fit: true), 60)
    assert {:ok, _} = Usage.settle(tenant, id, "12.5", provider_request_id: "response-#{id}")

    %{rows: [[monthly], [pack]]} =
      Repo.query!(
        "SELECT remaining FROM usage_grants WHERE tenant_id = $1 AND kind NOT IN ('fit', 'pack_fit') ORDER BY kind",
        [Ecto.UUID.dump!(tenant)]
      )

    assert Decimal.equal?(monthly, "737.5")
    assert Decimal.equal?(pack, 100)
    assert Decimal.equal?(Usage.balance(tenant), "837.5")

    assert Enum.map(Usage.entries(tenant), & &1["kind"]) ==
             ~w(grant grant grant grant reserve settle)
  end

  test "settlement and release are idempotent and do not cross tenants or reuse provider IDs" do
    {tenant, account} = account()
    grant_pro(tenant, account)
    {other, _} = account()
    id = Ecto.UUID.generate()
    session = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, session, id, 20)
    assert {:ok, _} = Usage.reserve(tenant, session, id, 20)
    assert {:error, :idempotency_conflict} = Usage.reserve(tenant, session, id, 21)
    assert {:error, :idempotency_conflict} = Usage.reserve(other, session, id, 20)
    assert {:error, :reservation_not_found} = Usage.settle(other, id, 10)
    assert {:error, :reservation_not_found} = Usage.release(other, id)
    assert {:error, :invalid_settlement} = Usage.settle(tenant, id, 21)
    assert {:ok, _} = Usage.settle(tenant, id, 10, provider_request_id: "provider-#{id}")
    assert {:ok, _} = Usage.settle(tenant, id, 10, provider_request_id: "provider-#{id}")
    assert {:error, :idempotency_conflict} = Usage.settle(tenant, id, 11)
    assert {:error, :reservation_finished} = Usage.release(tenant, id)
    next = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, session, next, 20)

    assert {:error, :provider_request_conflict} =
             Usage.settle(tenant, next, 10, provider_request_id: "provider-#{id}")

    assert {:ok, _} = Usage.release(tenant, next)
    assert {:ok, _} = Usage.release(tenant, next)
    assert {:error, :reservation_finished} = Usage.settle(tenant, next, 10)
    assert Decimal.equal?(Usage.balance(tenant), 740)
  end

  test "aggregate settled and held cost enforces the 75-credit session ceiling" do
    {tenant, account} = account()
    grant_pro(tenant, account)
    session = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, session, id, 60)
    assert {:error, :session_ceiling} = Usage.reserve(tenant, session, Ecto.UUID.generate(), 16)
    assert {:ok, _} = Usage.settle(tenant, id, 50)
    assert {:ok, _} = Usage.reserve(tenant, session, Ecto.UUID.generate(), 25)

    assert {:error, :session_ceiling} =
             Usage.reserve(tenant, session, Ecto.UUID.generate(), "0.000000001")
  end

  test "pack validity is 12 calendar months; refunds never resurrect expired credit" do
    {tenant, account} = account(:credits)
    purchased = ~U[2024-02-29 12:00:00.000000Z]
    assert {:ok, _} = Usage.top_up(tenant, :starter, "expired", purchased)

    %{rows: [[expiry]]} =
      Repo.query!(
        "SELECT expires_at FROM usage_grants WHERE tenant_id = $1 AND kind = 'top_up'",
        [Ecto.UUID.dump!(tenant)]
      )

    assert expiry == ~U[2025-02-28 12:00:00.000000Z]
    assert Decimal.equal?(Usage.balance(tenant), 0)
    now = account.period_start
    assert {:ok, _} = Usage.top_up(tenant, :workshop, "live", now)
    assert {:ok, _} = Usage.top_up(tenant, :workshop, "live", now)
    assert {:error, :idempotency_conflict} = Usage.top_up(tenant, :starter, "live", now)
    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), id, 75)

    Repo.query!(
      "UPDATE usage_grants SET expires_at = clock_timestamp() - interval '1 second', starts_at = clock_timestamp() - interval '1 year' WHERE tenant_id = $1 AND reference = 'live'",
      [Ecto.UUID.dump!(tenant)]
    )

    assert {:ok, _} = Usage.release(tenant, id)
    assert Decimal.equal?(Usage.balance(tenant), 0)
  end

  test "monthly grants do not roll over and grant caps cannot be bypassed by new references" do
    {tenant, account} = account()
    grant_pro(tenant, account)

    assert {:ok, _} =
             Usage.grant(
               tenant,
               :allowance,
               750,
               "monthly",
               account.period_start,
               account.period_end
             )

    assert {:error, :grant_cap} =
             Usage.grant(tenant, :allowance, 1, "extra", account.period_start, account.period_end)

    assert {:error, :grant_cap} =
             Usage.grant(tenant, :fit, 1, "extra-fit", account.period_start, account.period_end)

    Repo.query!(
      "UPDATE usage_grants SET expires_at = clock_timestamp() - interval '1 second', starts_at = clock_timestamp() - interval '1 month' WHERE tenant_id = $1",
      [Ecto.UUID.dump!(tenant)]
    )

    assert Decimal.equal?(Usage.balance(tenant), 0)
    assert Decimal.equal?(Usage.balance(tenant, fit: true), 0)
    {trial, trial_account} = account(:trial)

    assert {:ok, _} =
             Usage.grant(
               trial,
               :trial,
               15,
               "trial",
               trial_account.period_start,
               trial_account.period_end
             )

    assert {:error, :grant_cap} =
             Usage.grant(
               trial,
               :trial,
               1,
               "trial-again",
               trial_account.period_start,
               trial_account.period_end
             )
  end

  test "sandbox-hour caps account for held and measured seconds and reject unmetered compute" do
    {tenant, account} = account()
    grant_pro(tenant, account)
    session = Ecto.UUID.generate()

    assert {:error, :invalid_reservation} =
             Usage.reserve(tenant, session, Ecto.UUID.generate(), 1, sandbox_seconds: 3600)

    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, session, id, 75, sandbox_seconds: 54_000)

    Repo.query!(
      "UPDATE usage_reservations SET inserted_at = $2 WHERE id = $1",
      [Ecto.UUID.dump!(id), DateTime.add(account.period_start, -1, :second)]
    )

    assert {:error, :sandbox_cap} =
             Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1,
               sandbox_seconds: 1
             )

    assert {:error, :invalid_settlement} = Usage.settle(tenant, id, 1, sandbox_seconds: 54_000)
    assert {:error, :invalid_settlement} = Usage.settle(tenant, id, 75, sandbox_seconds: 54_001)
    assert {:ok, _} = Usage.settle(tenant, id, 40, sandbox_seconds: 3600)

    assert {:ok, _} =
             Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 40,
               sandbox_seconds: 3600
             )
  end

  test "retained and current versions share the storage cap; project usage is idempotent" do
    {tenant, _} = account(:credits)
    assert {:ok, _} = Usage.put_resource(tenant, :current_bytes, "object", 600_000_000)
    assert {:ok, _} = Usage.put_resource(tenant, :retained_bytes, "version", 400_000_000)
    assert {:error, :storage_cap} = Usage.put_resource(tenant, :retained_bytes, "another", 1)
    assert {:ok, _} = Usage.put_resource(tenant, :retained_bytes, "version", 0)
    assert {:ok, _} = Usage.put_resource(tenant, :current_bytes, "object", 1_000_000_000)
    for i <- 1..10, do: assert({:ok, _} = Usage.put_resource(tenant, :project, "project-#{i}", 1))
    assert {:ok, _} = Usage.put_resource(tenant, :project, "project-1", 1)
    assert {:error, :project_cap} = Usage.put_resource(tenant, :project, "project-11", 1)
    assert {:ok, _} = Usage.put_resource(tenant, :project, "project-1", 0)
    assert {:ok, _} = Usage.put_resource(tenant, :project, "project-11", 1)
  end

  test "storage above a downgraded cap permits incremental cleanup and unchanged usage" do
    {tenant, account} = account()
    assert {:ok, _} = Usage.put_resource(tenant, :current_bytes, "object", 2_000_000_000)
    assert {:ok, _} = Usage.put_resource(tenant, :retained_bytes, "version", 2_000_000_000)

    assert {:ok, _} =
             Usage.configure_account(tenant, :credits, account.period_start, account.period_end)

    assert {:ok, _} = Usage.put_resource(tenant, :current_bytes, "object", 2_000_000_000)

    assert {:error, :storage_cap} =
             Usage.put_resource(tenant, :current_bytes, "object", 2_000_000_001)

    assert {:error, :storage_cap} = Usage.put_resource(tenant, :retained_bytes, "new", 1)
    assert {:ok, _} = Usage.put_resource(tenant, :retained_bytes, "version", 0)
    assert {:ok, _} = Usage.put_resource(tenant, :current_bytes, "object", 1_500_000_000)
    assert {:error, :storage_cap} = Usage.put_resource(tenant, :retained_bytes, "new", 1)
    assert {:ok, _} = Usage.put_resource(tenant, :current_bytes, "object", 500_000_000)
    assert {:ok, _} = Usage.put_resource(tenant, :retained_bytes, "new", 500_000_000)

    assert {:error, :storage_cap} =
             Usage.put_resource(tenant, :retained_bytes, "new", 500_000_001)
  end

  test "project counts above a downgraded cap permit deleting projects one at a time" do
    {tenant, account} = account(:credits)
    for i <- 1..10, do: assert({:ok, _} = Usage.put_resource(tenant, :project, "project-#{i}", 1))

    assert {:ok, _} =
             Usage.configure_account(tenant, :free, account.period_start, account.period_end)

    assert {:ok, _} = Usage.put_resource(tenant, :project, "project-1", 1)
    assert {:error, :project_cap} = Usage.put_resource(tenant, :project, "project-11", 1)
    for i <- 1..7, do: assert({:ok, _} = Usage.put_resource(tenant, :project, "project-#{i}", 0))
    assert {:error, :project_cap} = Usage.put_resource(tenant, :project, "project-11", 1)
    assert {:ok, _} = Usage.put_resource(tenant, :project, "project-8", 0)
    assert {:ok, _} = Usage.put_resource(tenant, :project, "project-11", 1)
  end

  test "top-up retries without timestamps reuse the purchase while explicit conflicts fail" do
    {tenant, _} = account(:credits)
    assert {:ok, first} = Usage.top_up(tenant, :starter, "payment")
    assert {:ok, ^first} = Usage.top_up(tenant, :starter, "payment")
    assert {:error, :idempotency_conflict} = Usage.top_up(tenant, :workshop, "payment")

    assert {:error, :idempotency_conflict} =
             Usage.top_up(tenant, :starter, "payment", ~U[2026-01-01 00:00:00Z])

    assert Decimal.equal?(Usage.balance(tenant), 100)
    assert Decimal.equal?(Usage.balance(tenant, fit: true), 10)
    assert Enum.map(Usage.entries(tenant), & &1["kind"]) == ~w(grant grant)
  end

  test "pack references validate their length and reserved fit namespace before inserting" do
    {tenant, account} = account()
    reference = String.duplicate("a", 196)
    assert {:ok, _} = Usage.top_up(tenant, :starter, reference)

    for invalid <- [
          String.duplicate("a", 197),
          String.duplicate("a", 200),
          "fit:external",
          "fit:" <> reference
        ] do
      assert {:error, :invalid_grant} = Usage.top_up(tenant, :starter, invalid)
    end

    assert {:error, :invalid_grant} =
             Usage.grant(
               tenant,
               :fit,
               1,
               "fit:external",
               account.period_start,
               account.period_end
             )

    assert {:ok, _} =
             Usage.grant(
               tenant,
               :fit,
               1,
               String.duplicate("b", 200),
               account.period_start,
               account.period_end
             )

    assert Decimal.equal?(Usage.balance(tenant), 100)
    assert Decimal.equal?(Usage.balance(tenant, fit: true), 11)
  end

  test "concurrency slots remain occupied until the session closes with no pending requests" do
    {tenant, account} = account()
    grant_pro(tenant, account)
    first = Ecto.UUID.generate()
    second = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, first, id, 1)
    assert {:ok, _} = Usage.reserve(tenant, second, Ecto.UUID.generate(), 1)

    assert {:error, :concurrency_cap} =
             Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    assert {:error, :reservations_pending} = Usage.close_session(tenant, first)
    assert {:ok, _} = Usage.release(tenant, id)
    assert {:ok, :closed} = Usage.close_session(tenant, first)
    assert {:error, :inactive_session} = Usage.reserve(tenant, first, Ecto.UUID.generate(), 1)
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "free and expired billing periods deny compute without removing downloads or credit" do
    {tenant, account} = account()
    grant_pro(tenant, account)

    assert {:ok, _} =
             Usage.configure_account(tenant, :free, account.period_start, account.period_end)

    assert {:error, :read_only} =
             Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    assert Decimal.equal?(Usage.balance(tenant), 750)

    assert {:ok, _} =
             Usage.configure_account(
               tenant,
               :pro,
               DateTime.shift(account.period_start, month: -2),
               DateTime.shift(account.period_end, month: -2)
             )

    assert {:error, :read_only} =
             Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "breaker pages once at the scaled entitlement threshold and stops only trials" do
    {tenant, account} = account()

    {:ok, account} =
      Usage.configure_account(
        tenant,
        :pro,
        account.period_start,
        DateTime.add(account.period_start, 30 * 86400, :second)
      )

    grant_pro(tenant, account)
    {trial, trial_account} = account(:trial)

    assert {:ok, _} =
             Usage.grant(
               trial,
               :trial,
               15,
               "trial",
               trial_account.period_start,
               trial_account.period_end
             )

    session = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, session, Ecto.UUID.generate(), 70)
    refute_enqueued(worker: Clay.Usage.BreakerPage)
    trial_session = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(trial, trial_session, Ecto.UUID.generate(), 1)
    second = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, second, Ecto.UUID.generate(), 8)
    refute_enqueued(worker: Clay.Usage.BreakerPage)
    assert {:ok, _} = Usage.reserve(tenant, second, Ecto.UUID.generate(), 1)
    assert_enqueued(worker: Clay.Usage.BreakerPage)
    assert {:error, :breaker_open} = Usage.reserve(trial, trial_session, Ecto.UUID.generate(), 1)
    assert {:ok, _} = Usage.reserve(tenant, session, Ecto.UUID.generate(), 1)
    assert [%{args: %{"day" => day}}] = all_enqueued(worker: Clay.Usage.BreakerPage)

    %{rows: [[threshold, admitted]]} =
      Repo.query!("SELECT threshold_credits, admitted_credits FROM usage_breaker_days")

    expected =
      Decimal.div(
        Decimal.new(2400),
        Decimal.div(Decimal.new(DateTime.diff(account.period_end, account.period_start)), 86400)
      )

    assert Decimal.compare(Decimal.abs(Decimal.sub(threshold, expected)), "0.000000001") == :lt
    assert Decimal.equal?(admitted, 80)
    ref = :telemetry_test.attach_event_handlers(self(), [[:clay, :usage, :breaker, :page]])
    on_exit(fn -> :telemetry.detach(ref) end)

    assert capture_log(fn ->
             assert :ok = perform_job(Clay.Usage.BreakerPage, %{"day" => day})
           end) =~ "Usage breaker tripped"

    assert_received {[:clay, :usage, :breaker, :page], ^ref, %{count: 1}, %{day: %Date{}}}
    assert :ok = perform_job(Clay.Usage.BreakerPage, %{"day" => day})
    refute_received {[:clay, :usage, :breaker, :page], ^ref, _, _}
  end

  test "fit holds cannot consume ordinary credits and ordinary work cannot consume fit credits" do
    {tenant, _} = account(:credits)
    assert {:ok, _} = Usage.top_up(tenant, :starter, "pack")
    id = Ecto.UUID.generate()
    session = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, session, id, 10, fit: true)
    assert Decimal.equal?(Usage.balance(tenant), 100)
    assert Decimal.equal?(Usage.balance(tenant, fit: true), 0)

    assert {:error, :insufficient_credits} =
             Usage.reserve(tenant, session, Ecto.UUID.generate(), 1, fit: true)

    assert {:ok, _} = Usage.release(tenant, id)
    assert {:ok, :closed} = Usage.close_session(tenant, session)

    for cost <- [75, 25] do
      session = Ecto.UUID.generate()
      id = Ecto.UUID.generate()
      assert {:ok, _} = Usage.reserve(tenant, session, id, cost)
      assert {:ok, _} = Usage.settle(tenant, id, cost)
      assert {:ok, :closed} = Usage.close_session(tenant, session)
    end

    assert Decimal.equal?(Usage.balance(tenant, fit: true), 10)

    assert {:error, :insufficient_credits} =
             Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "pack accounts advance their quota month without losing live credits or buying more" do
    {tenant, account} = account(:credits)
    assert {:ok, _} = Usage.top_up(tenant, :starter, "pack")

    assert {:ok, _} =
             Usage.configure_account(
               tenant,
               :credits,
               DateTime.shift(account.period_start, month: -2),
               DateTime.shift(account.period_end, month: -2)
             )

    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
    assert Decimal.equal?(Usage.balance(tenant), 99)
    assert Enum.map(Usage.entries(tenant), & &1["kind"]) == ~w(grant grant reserve)
    updated = Repo.get!(Clay.Usage.Account, tenant)
    assert DateTime.compare(updated.period_end, DateTime.utc_now()) == :gt
  end

  test "invalid amounts and billing periods leave balances unchanged" do
    {tenant, account} = account()
    grant_pro(tenant, account)

    for value <- ["NaN", "-1", "0", "0.0000000001"] do
      assert {:error, :invalid_reservation} =
               Usage.reserve(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), value)
    end

    assert {:error, :invalid_grant} =
             Usage.grant(
               tenant,
               :allowance,
               "NaN",
               "nan",
               account.period_start,
               account.period_end
             )

    assert {:error, %Ecto.Changeset{}} =
             Usage.configure_account(tenant, :pro, account.period_end, account.period_start)

    assert Decimal.equal?(Usage.balance(tenant), 750)
  end

  test "a refused trial can commit a page while creating no hold, and a new UTC day admits trials" do
    {trial, trial_account} = account(:trial)

    assert {:ok, _} =
             Usage.grant(
               trial,
               :trial,
               15,
               "trial",
               trial_account.period_start,
               trial_account.period_end
             )

    assert {:error, :breaker_open} =
             Usage.reserve(trial, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    assert_enqueued(worker: Clay.Usage.BreakerPage)
    assert Decimal.equal?(Usage.balance(trial), 15)
    assert Enum.map(Usage.entries(trial), & &1["kind"]) == ["grant"]
    {paid, paid_account} = account()
    grant_pro(paid, paid_account)
    Repo.query!("UPDATE usage_breaker_days SET day = day - 1")
    assert {:ok, _} = Usage.reserve(trial, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "definer functions grant narrow callers execution without table access or public execution" do
    {tenant, account} = account()
    grant_pro(tenant, account)
    role = "usage_test_#{System.unique_integer([:positive])}"
    Repo.query!("CREATE ROLE #{role}")
    Repo.query!("GRANT USAGE ON SCHEMA public TO #{role}")

    Repo.query!(
      "GRANT EXECUTE ON FUNCTION public.reserve(uuid, uuid, uuid, numeric, bigint, boolean), public.settle(uuid, uuid, numeric, bigint, text), public.release(uuid, uuid) TO #{role}"
    )

    %{rows: [[false, true, false]]} =
      Repo.query!(
        "SELECT has_table_privilege($1, 'public.usage_grants', 'UPDATE'), has_function_privilege($1, 'public.reserve(uuid,uuid,uuid,numeric,bigint,boolean)', 'EXECUTE'), has_function_privilege('public', 'public.reserve(uuid,uuid,uuid,numeric,bigint,boolean)', 'EXECUTE')",
        [role]
      )

    Repo.query!("SET LOCAL ROLE #{role}")
    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), id, 10)
    assert {:ok, _} = Usage.settle(tenant, id, 5)
    another = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(tenant, Ecto.UUID.generate(), another, 10)
    assert {:ok, _} = Usage.release(tenant, another)
    Repo.query!("RESET ROLE")
    assert Decimal.equal?(Usage.balance(tenant), 745)
  end
end
