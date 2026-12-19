defmodule Clay.BillingTest do
  # shared: application config billing_catalog, stripe, Clay.Turnstile is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo
  import Ecto.Query
  import Clay.AccountsFixtures
  alias Clay.{Accounts, Billing, Repo, Usage}
  alias Clay.Accounts.Scope

  alias Clay.Billing.{
    Catalog,
    Checkout,
    Customer,
    Founder,
    Invoice,
    RenewalJob,
    Stripe,
    Subscription
  }

  alias Clay.BillingFixtures, as: Fixture
  alias Clay.Usage.{Account, Grant}

  setup do
    original = Stripe.config()
    original_catalog = Catalog.all()
    turnstile = Application.get_env(:clay, Clay.Turnstile)
    state = start_supervised!({Agent, fn -> %{requests: [], subscriptions: %{}} end})

    Application.put_env(
      :clay,
      :stripe,
      Keyword.merge(original,
        secret_key: "sk_test_local_fixture",
        webhook_secret: "whsec_local_fixture",
        plug: {Fixture, state}
      )
    )

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "success" => true,
        "action" => "checkout",
        "hostname" => "fixture.local"
      })
    end)

    Application.put_env(:clay, Clay.Turnstile,
      site_key: "fixture",
      secret_key: "fixture",
      hostname: "fixture.local",
      request_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      Application.put_env(:clay, :stripe, original)
      Application.put_env(:clay, :billing_catalog, original_catalog)

      if turnstile,
        do: Application.put_env(:clay, Clay.Turnstile, turnstile),
        else: Application.delete_env(:clay, Clay.Turnstile)
    end)

    user = user_fixture()
    %{user: user, scope: Scope.for_user(user), state: state}
  end

  test "missing customers and non-founder offers refuse without creating rows", c do
    assert {:error, :customer_not_found} = Billing.portal(c.scope)
    assert {:error, :not_founder_offer} = Billing.invite_founder(c.user, "starter")
    assert Repo.get(Customer, c.scope.tenant_id) == nil
    assert Repo.aggregate(Founder, :count) == 0
  end

  test "malformed Stripe customer replies store no customer", c do
    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(Stripe.config(), :plug, fn conn ->
        Req.Test.json(conn, %{"livemode" => false})
      end)
    )

    assert {:error, :invalid_stripe_response} = Billing.customer(c.user)
    assert Repo.get(Customer, c.scope.tenant_id) == nil
  end

  test "malformed Stripe checkout replies roll back the checkout", c do
    assert {:ok, customer} = Billing.customer(c.user)

    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(Stripe.config(), :plug, fn conn ->
        Req.Test.json(conn, %{"id" => "cs_invalid", "livemode" => false})
      end)
    )

    assert {:error, :invalid_stripe_response} = Billing.checkout(c.scope, "starter")
    assert Repo.get(Customer, c.scope.tenant_id) == customer

    refute Repo.exists?(
             from checkout in Checkout, where: checkout.tenant_id == ^c.scope.tenant_id
           )
  end

  test "malformed Stripe portal replies refuse the session", c do
    assert {:ok, customer} = Billing.customer(c.user)

    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(Stripe.config(), :plug, fn conn ->
        Req.Test.json(conn, %{"id" => "bps_invalid"})
      end)
    )

    assert {:error, :invalid_stripe_response} = Billing.portal(c.scope)
    assert Repo.get(Customer, c.scope.tenant_id) == customer
  end

  test "a subscription naming another customer cannot change billing state", c do
    {checkout, customer} = checkout(c, "pro_monthly")
    invalid = %{"id" => "sub_invalid", "customer" => "cus_other", "livemode" => false}

    assert {:error, :invalid_subscription} =
             Repo.transact(fn ->
               Clay.Billing.Events.mirror_current(customer.stripe_id, "sub_invalid", invalid, 0)
             end)

    assert Repo.get(Subscription, "sub_invalid") == nil
    assert Repo.get!(Checkout, checkout.id).state == "pending"
    assert Decimal.equal?(Usage.balance(c.scope.tenant_id), 0)
  end

  test "Checkout uses configured Stripe prices and Tax, and returning grants nothing", %{
    conn: conn,
    scope: scope,
    user: user,
    state: state
  } do
    conn =
      conn
      |> log_in_user(user)
      |> post("/billing/checkout", %{"offer" => "starter", "cf-turnstile-response" => "fixture"})

    assert redirected_to(conn) == "https://checkout.stripe.com/c/pay/test"

    for key <- Map.keys(Catalog.all()) -- ["starter"] do
      assert {:ok, %{id: id}} = Billing.checkout(scope, key)
      checkout = Repo.get_by!(Checkout, stripe_id: id)

      if checkout.offer["mode"] == "subscription" do
        customer = Repo.get!(Customer, scope.tenant_id)

        assert {:ok, :processed} =
                 deliver(
                   Fixture.event("checkout.session.expired", Fixture.session(checkout, customer))
                 )
      end
    end

    assert Decimal.equal?(Usage.balance(scope.tenant_id), 0)
    assert Repo.get(Account, scope.tenant_id) == nil

    returned =
      conn
      |> get("/billing/return?session_id=cs_forged&paid=true&offer=pro_annual")

    assert json_response(returned, 200)["message"] =~ "verified webhooks"
    assert Decimal.equal?(Usage.balance(scope.tenant_id), 0)
    requests = Agent.get(state, & &1.requests)
    assert Enum.count(requests, fn {_, path, _, _} -> path == "/v1/customers" end) == 1

    for {"POST", "/v1/checkout/sessions", headers, form} <- requests do
      assert form["automatic_tax[enabled]"] == "true"
      assert form["customer_update[address]"] == "auto"
      assert form["billing_address_collection"] == "required"
      assert form["line_items[0][quantity]"] == "1"

      assert form["line_items[0][price]"] in Enum.map(Catalog.all(), fn {_, o} ->
               o["price_id"]
             end)

      return_uri = URI.parse(form["success_url"])
      configured_uri = URI.parse(Stripe.config()[:return_url])
      assert %{return_uri | query: configured_uri.query} == configured_uri
      assert URI.decode_query(return_uri.query)["checkout_id"] == form["metadata[checkout_id]"]
      assert form["cancel_url"] == form["success_url"]
      assert {"stripe-version", "2025-06-30.basil"} in headers
      assert {"idempotency-key", form["metadata[checkout_id]"]} in headers

      if form["mode"] == "subscription",
        do:
          assert(
            form["subscription_data[metadata][checkout_id]"] == form["metadata[checkout_id]"]
          )
    end
  end

  test "a signed raw pack payment and distinct duplicate events grant once", context do
    {checkout, customer} = checkout(context, "workshop")
    object = Fixture.session(checkout, customer)
    event = Fixture.event("checkout.session.completed", object)
    body = Jason.encode!(event, pretty: true)
    assert json_response(webhook(context.conn, body, Fixture.sign(body)), 200)["received"]
    assert json_response(webhook(context.conn, body, Fixture.sign(body)), 200)["received"]

    assert {:ok, :processed} =
             deliver(Fixture.event("checkout.session.async_payment_succeeded", object))

    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 275)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id, fit: true), "27.5")
    assert length(Usage.entries(context.user.tenant_id)) == 2
    assert Repo.get!(Account, context.user.tenant_id).plan == :credits
    grant = Repo.get_by!(Grant, tenant_id: context.user.tenant_id, kind: "top_up")
    assert grant.expires_at == DateTime.shift(grant.starts_at, month: 12)
    id = Ecto.UUID.generate()
    assert {:ok, _} = Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), id, 1)
    assert {:ok, _} = Usage.settle(context.user.tenant_id, id, 1)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 274)
  end

  test "pack validity does not stretch or reset the monthly sandbox quota", context do
    {first_checkout, customer} = checkout(context, "starter")
    purchased = System.system_time(:second) - 10 * 86400
    object = Fixture.session(first_checkout, customer, %{"created" => purchased})
    assert {:ok, :processed} = deliver(Fixture.event("checkout.session.completed", object))
    account = Repo.get!(Account, context.user.tenant_id)
    assert account.period_end == DateTime.shift(account.period_start, month: 1)
    session = Ecto.UUID.generate()
    request = Ecto.UUID.generate()

    assert {:ok, _} =
             Usage.reserve(context.user.tenant_id, session, request, 40, sandbox_seconds: 54_000)

    assert {:ok, _} = Usage.settle(context.user.tenant_id, request, 40, sandbox_seconds: 54_000)
    assert {:ok, :closed} = Usage.close_session(context.user.tenant_id, session)
    {second_checkout, customer} = checkout(context, "starter")

    assert {:ok, :processed} =
             deliver(
               Fixture.event(
                 "checkout.session.completed",
                 Fixture.session(second_checkout, customer)
               )
             )

    assert Repo.get!(Account, context.user.tenant_id).period_start == account.period_start
    assert Repo.get!(Account, context.user.tenant_id).period_end == account.period_end

    assert {:error, :sandbox_cap} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1,
               sandbox_seconds: 1
             )

    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 160)
  end

  test "a distinct duplicate pack event cannot reactivate a read-only account", context do
    {checkout, customer} = checkout(context, "starter")
    object = Fixture.session(checkout, customer)
    assert {:ok, :processed} = deliver(Fixture.event("checkout.session.completed", object))
    account = Repo.get!(Account, context.user.tenant_id)

    assert {:ok, _} =
             Usage.configure_account(
               context.user.tenant_id,
               :free,
               account.period_start,
               account.period_end
             )

    assert {:ok, :processed} =
             deliver(Fixture.event("checkout.session.async_payment_succeeded", object))

    assert Repo.get!(Account, context.user.tenant_id).plan == :free
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 100)
  end

  test "unpaid sessions, invalid signatures, stale timestamps and live events grant nothing",
       context do
    {checkout, customer} = checkout(context, "starter")

    assert {:ok, :unpaid} =
             deliver(
               Fixture.event(
                 "checkout.session.completed",
                 Fixture.session(checkout, customer, %{"payment_status" => "unpaid"})
               )
             )

    body =
      Fixture.event("checkout.session.completed", Fixture.session(checkout, customer))
      |> Jason.encode!()

    for header <- [
          nil,
          "garbage",
          Fixture.sign(body, "wrong"),
          Fixture.sign(body, "whsec_local_fixture", System.system_time(:second) - 301),
          Fixture.sign(body, "whsec_local_fixture", System.system_time(:second) + 301)
        ] do
      assert {:error, :invalid_webhook} = Billing.receive_webhook(body, header)
    end

    assert json_response(webhook(context.conn, body <> " ", Fixture.sign(body)), 400)["error"]

    event =
      Fixture.event("checkout.session.completed", Fixture.session(checkout, customer), %{
        "livemode" => true
      })

    assert {:error, :invalid_webhook} = deliver(event)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
    assert Repo.get!(Checkout, checkout.id).state == "pending"
  end

  test "paid monthly subscription mirrors state and grants only after a paid invoice", context do
    {checkout, customer} = checkout(context, "pro_monthly")
    sub = Fixture.subscription(checkout, customer)
    invoice = Fixture.invoice(sub)
    event = Fixture.event("invoice.paid", invoice)
    assert {:error, :subscription_not_ready} = deliver(event)
    assert event_count(event["id"]) == 0

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.completed", Fixture.session(checkout, customer))
             )

    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
    mirror(context, sub)
    assert Repo.get!(Subscription, sub["id"]).status == "active"
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
    assert {:ok, :processed} = deliver(event)
    assert {:ok, :duplicate} = deliver(event)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id, fit: true), 50)
    assert length(Usage.entries(context.user.tenant_id)) == 2
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro
    assert {:error, :subscription_exists} = Billing.checkout(context.scope, "pro_annual")
  end

  test "annual subscriptions schedule separate monthly grants and do not expose the whole year",
       context do
    {checkout, customer} = checkout(context, "pro_annual")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)

    assert Repo.aggregate(
             from(g in Grant,
               where: g.tenant_id == ^context.user.tenant_id and g.kind == "allowance"
             ),
             :count
           ) == 12

    assert length(Usage.entries(context.user.tenant_id)) == 24

    for grant <- Repo.all(from g in Grant, where: g.tenant_id == ^context.user.tenant_id) do
      assert DateTime.diff(grant.expires_at, grant.starts_at, :day) in 28..31
    end
  end

  test "cancellation and delayed lifecycle events use Stripe's current state and never grant credits",
       context do
    {checkout, customer} = checkout(context, "pro_monthly")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    canceled = Map.put(sub, "status", "canceled")
    Agent.update(context.state, &put_in(&1, [:subscriptions, sub["id"]], canceled))
    assert {:ok, :processed} = deliver(Fixture.event("customer.subscription.deleted", canceled))
    assert Repo.get!(Account, context.user.tenant_id).plan == :free

    assert {:ok, :processed} =
             deliver(Fixture.event("customer.subscription.updated", sub, %{"created" => 1}))

    assert Repo.get!(Subscription, sub["id"]).status == "canceled"

    assert {:error, :read_only} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)
  end

  test "catalog edits affect new purchases while existing Checkouts keep their grant snapshot",
       context do
    catalog = Catalog.all()

    custom =
      catalog["starter"]
      |> Map.merge(%{
        "credits" => "42",
        "fit_credits" => "4.2",
        "months" => 24,
        "price_id" => "price_test_custom"
      })

    Application.put_env(:clay, :billing_catalog, Map.put(catalog, "custom", custom))
    {checkout, customer} = checkout(context, "custom")

    Application.put_env(
      :clay,
      :billing_catalog,
      Map.put(catalog, "custom", Map.put(custom, "credits", "900"))
    )

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.completed", Fixture.session(checkout, customer))
             )

    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 42)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id, fit: true), "4.2")
    grant = Repo.get_by!(Grant, tenant_id: context.user.tenant_id, kind: "top_up")
    assert grant.expires_at == DateTime.shift(grant.starts_at, month: 24)
  end

  test "founder capacity reserves before payment, releases expired sessions and records paid seats",
       context do
    Application.put_env(
      :clay,
      :billing_catalog,
      put_in(Catalog.all(), ["founding_pack", "seat_limit"], 1)
    )

    {checkout, customer} = checkout(context, "founding_pack")
    assert Billing.founder_seats("founding_pack") == %{sold: 0, reserved: 1}
    other = Scope.for_user(user_fixture())
    assert {:error, :founder_sold_out} = Billing.checkout(other, "founding_pack")

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.expired", Fixture.session(checkout, customer))
             )

    assert Billing.founder_seats("founding_pack") == %{sold: 0, reserved: 0}
    {new_checkout, customer} = checkout(context, "founding_pack")

    assert {:ok, :processed} =
             deliver(
               Fixture.event(
                 "checkout.session.completed",
                 Fixture.session(new_checkout, customer)
               )
             )

    assert Billing.founder_seats("founding_pack") == %{sold: 1, reserved: 0}
    assert {:error, :founder_already_reserved} = Billing.checkout(context.scope, "founding_pack")
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)
    grant = Repo.get_by!(Grant, tenant_id: context.user.tenant_id, kind: "top_up")
    assert grant.expires_at == DateTime.shift(grant.starts_at, month: 24)
  end

  test "founder year starts on first login or the invitation deadline, whichever comes first",
       context do
    user = unconfirmed_user_fixture()
    invited = DateTime.utc_now() |> DateTime.add(-5, :day)
    assert {:ok, founder} = Billing.invite_founder(user, "founding_pro", invited)
    assert founder.starts_at == DateTime.add(invited, 30, :day)
    assert {:ok, {logged_in, _}} = Accounts.login_user_by_magic_link(magic_token(user))
    founder = Repo.get!(Founder, founder.id)
    assert DateTime.truncate(founder.starts_at, :second) == logged_in.confirmed_at
    later_user = user_fixture()
    old_invite = DateTime.utc_now() |> DateTime.add(-40, :day)
    assert {:ok, late} = Billing.invite_founder(later_user, "founding_pro", old_invite)
    assert {:ok, _} = Accounts.login_user_by_magic_link(magic_token(later_user))
    assert Repo.get!(Founder, late.id).starts_at == DateTime.add(old_invite, 30, :day)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
  end

  test "an invitation uses the persisted first login even when its caller holds a stale user",
       _context do
    before_login = unconfirmed_user_fixture()
    invited_at = DateTime.utc_now() |> DateTime.add(-1, :day)
    assert {:ok, {logged_in, _}} = Accounts.login_user_by_magic_link(magic_token(before_login))
    assert {:ok, founder} = Billing.invite_founder(before_login, "founding_pro", invited_at)
    assert DateTime.truncate(founder.starts_at, :second) == logged_in.confirmed_at
    assert founder.first_login_at == founder.starts_at
  end

  test "customer portal binds to the signed-in tenant and guest billing routes deny access",
       context do
    checkout(context, "starter")
    conn = context.conn |> log_in_user(context.user) |> post("/billing/portal", %{})
    assert redirected_to(conn) == "https://billing.stripe.com/p/session/test"

    assert {"POST", "/v1/billing_portal/sessions", _, form} =
             Agent.get(context.state, &hd(&1.requests))

    assert form["customer"] == Repo.get!(Customer, context.user.tenant_id).stripe_id

    for {method, path} <- [
          {:post, "/billing/checkout"},
          {:post, "/billing/portal"},
          {:get, "/billing/return"}
        ] do
      assert redirected_to(dispatch(context.conn, @endpoint, method, path, %{})) ==
               "/users/log-in"
    end
  end

  test "forged tenant and Customer IDs cannot choose another account's billing customer",
       context do
    {_, victim_customer} = checkout(context, "starter")
    attacker = user_fixture()

    forged = %{
      "offer" => "starter",
      "cf-turnstile-response" => "fixture",
      "tenant_id" => context.user.tenant_id,
      "customer" => victim_customer.stripe_id
    }

    conn = context.conn |> log_in_user(attacker) |> post("/billing/checkout", forged)
    assert redirected_to(conn) == "https://checkout.stripe.com/c/pay/test"
    assert {"POST", "/v1/checkout/sessions", _, form} = Agent.get(context.state, &hd(&1.requests))
    attacker_customer = Repo.get!(Customer, attacker.tenant_id)
    assert form["customer"] == attacker_customer.stripe_id
    refute form["customer"] == victim_customer.stripe_id
    conn = conn |> post("/billing/portal", forged)
    assert redirected_to(conn) == "https://billing.stripe.com/p/session/test"

    assert {"POST", "/v1/billing_portal/sessions", _, form} =
             Agent.get(context.state, &hd(&1.requests))

    assert form["customer"] == attacker_customer.stripe_id
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
  end

  test "mismatched tenants and unknown Checkouts roll back the dedup marker and every grant",
       context do
    {checkout, customer} = checkout(context, "starter")
    other = Scope.for_user(user_fixture())
    {:ok, _} = Billing.checkout(other, "starter")
    other_customer = Repo.get!(Customer, other.tenant_id)
    object = Fixture.session(checkout, other_customer)
    event = Fixture.event("checkout.session.completed", object)
    assert {:error, :checkout_not_found} = deliver(event)
    assert event_count(event["id"]) == 0
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)

    assert {:ok, :processed} =
             deliver(put_in(event, ["data", "object", "customer"], customer.stripe_id))
  end

  test "client rejects live credentials and remote API hosts before issuing requests", context do
    for opts <- [[secret_key: "sk_live_forbidden"], [base_url: "https://api.stripe.com/v1"]] do
      Application.put_env(:clay, :stripe, Keyword.merge(Stripe.config(), opts))
      assert {:error, :test_mode_required} = Stripe.request(:post, "/customers", [])
    end

    assert Agent.get(context.state, & &1.requests) == []
  end

  test "real HTTP transport encodes Stripe forms and headers against a loopback fixture",
       context do
    listener =
      start_supervised!(
        {Bandit, plug: {Fixture, context.state}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)

    Application.put_env(
      :clay,
      :stripe,
      Stripe.config()
      |> Keyword.delete(:plug)
      |> Keyword.put(:base_url, "http://127.0.0.1:#{port}/v1")
    )

    {checkout, customer} = checkout(context, "starter")
    assert String.starts_with?(customer.stripe_id, "cus_")
    assert String.starts_with?(checkout.stripe_id, "cs_test_")
    assert {:ok, "https://billing.stripe.com/p/session/test"} = Billing.portal(context.scope)
  end

  test "a new catalog can increase Pro credits without changing billing code", context do
    Application.put_env(
      :clay,
      :billing_catalog,
      put_in(Catalog.all(), ["pro_monthly", "credits"], "1200")
    )

    {checkout, customer} = checkout(context, "pro_monthly")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 1200)
  end

  test "annual Pro advances to the next paid month without repurchasing or carrying credit over",
       context do
    {checkout, customer} = checkout(context, "pro_annual")
    now = DateTime.utc_now(:second)
    start = DateTime.shift(now, month: -1) |> DateTime.add(-10, :second)
    finish = DateTime.shift(start, month: 12)
    sub = Fixture.subscription(checkout, customer)

    sub =
      sub
      |> Map.put("billing_cycle_anchor", DateTime.to_unix(start))
      |> put_in(["items", "data", Access.at(0), "current_period_start"], DateTime.to_unix(start))
      |> put_in(["items", "data", Access.at(0), "current_period_end"], DateTime.to_unix(finish))

    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    account = Repo.get!(Account, context.user.tenant_id)
    assert DateTime.compare(account.period_start, start) == :gt
    first_end = DateTime.shift(start, month: 1) |> Map.put(:microsecond, {0, 6})
    first_start = start |> Map.put(:microsecond, {0, 6})

    assert {:ok, _} =
             Usage.configure_account(context.user.tenant_id, :pro, first_start, first_end)

    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)

    assert {:ok, _} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    advanced = Repo.get!(Account, context.user.tenant_id)
    assert advanced.period_start == first_end
    assert advanced.period_end == DateTime.shift(first_start, month: 2)
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 749)
    assert length(Usage.entries(context.user.tenant_id)) == 25
  end

  test "paid Founding Pro invoices mark one sold seat and grant monthly allowances", context do
    invited_at = DateTime.utc_now() |> DateTime.add(-1, :day)
    assert {:ok, _} = Billing.invite_founder(context.user, "founding_pro", invited_at)
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    assert Billing.founder_seats("founding_pro") == %{sold: 1, reserved: 0}
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)
    assert length(Usage.entries(context.user.tenant_id)) == 24
  end

  test "invalid invoices roll back grants, account changes and the event marker", context do
    {checkout, customer} = checkout(context, "pro_annual")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)

    shortened =
      put_in(
        invoice,
        ["lines", "data", Access.at(0), "period", "end"],
        System.system_time(:second) + 86400
      )

    event = Fixture.event("invoice.paid", shortened)
    assert {:error, :invalid_invoice_period} = deliver(event)
    assert event_count(event["id"]) == 0
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
    assert Repo.get(Account, context.user.tenant_id) == nil
    assert {:ok, :processed} = deliver(put_in(event, ["data", "object"], invoice))
  end

  test "Checkout failure rolls back its customer and founder capacity reservation", context do
    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(Stripe.config(), :plug, fn conn ->
        if conn.request_path == "/v1/customers",
          do: Fixture.call(conn, context.state),
          else: Plug.Conn.send_resp(conn, 503, "unavailable")
      end)
    )

    assert {:error, :stripe_unavailable} = Billing.checkout(context.scope, "founding_pack")
    assert Repo.get(Customer, context.user.tenant_id) == nil
    assert Billing.founder_seats("founding_pack") == %{sold: 0, reserved: 0}
  end

  test "unknown catalog offers and failed human checks create no Stripe objects", context do
    assert {:error, :unknown_offer} = Billing.checkout(context.scope, "absent")

    conn =
      context.conn
      |> log_in_user(context.user)
      |> post("/billing/checkout", %{"offer" => "starter"})

    assert json_response(conn, 422)["error"] == "Checkout unavailable"
    assert Agent.get(context.state, & &1.requests) == []
  end

  test "concurrent replay across independent database transactions grants exactly once",
       _context do
    alias Ecto.Adapters.SQL.Sandbox
    user = Sandbox.unboxed_run(Repo, fn -> unconfirmed_user_fixture() end)
    event_id = "evt_" <> Ecto.UUID.generate()
    on_exit(fn -> cleanup_unboxed([user], [event_id]) end)

    {checkout, customer} =
      Sandbox.unboxed_run(Repo, fn -> checkout(%{scope: Scope.for_user(user)}, "starter") end)

    event =
      Fixture.event("checkout.session.completed", Fixture.session(checkout, customer), %{
        "id" => event_id
      })

    supervisor = start_supervised!(Task.Supervisor)

    tasks =
      for _ <- 1..2 do
        Task.Supervisor.async_nolink(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn -> deliver(event) end)
        end)
      end

    results = Enum.map(tasks, &Task.await(&1, to_timeout(second: 5)))
    assert Enum.sort(results) == Enum.sort([{:ok, :processed}, {:ok, :duplicate}])

    Sandbox.unboxed_run(Repo, fn ->
      assert Decimal.equal?(Usage.balance(user.tenant_id), 100)
      assert length(Usage.entries(user.tenant_id)) == 2
    end)
  end

  test "concurrent founder purchases cannot reserve the last seat twice", _context do
    alias Ecto.Adapters.SQL.Sandbox

    Application.put_env(
      :clay,
      :billing_catalog,
      put_in(Catalog.all(), ["founding_pack", "seat_limit"], 1)
    )

    users = Sandbox.unboxed_run(Repo, fn -> for _ <- 1..2, do: unconfirmed_user_fixture() end)
    on_exit(fn -> cleanup_unboxed(users, []) end)
    supervisor = start_supervised!(Task.Supervisor)

    tasks =
      for user <- users do
        Task.Supervisor.async_nolink(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Billing.checkout(Scope.for_user(user), "founding_pack")
          end)
        end)
      end

    results = Enum.map(tasks, &Task.await(&1, to_timeout(second: 5)))
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :founder_sold_out} in results

    Sandbox.unboxed_run(Repo, fn ->
      assert Billing.founder_seats("founding_pack") == %{sold: 0, reserved: 1}
    end)
  end

  test "monthly credits and quota use the exact verified February 28 through March 31 interval",
       context do
    {checkout, customer} = checkout(context, "pro_monthly")
    start = ~U[2027-02-28 12:00:00.000000Z]
    finish = ~U[2027-03-31 12:00:00.000000Z]
    sub = subscription_period(checkout, customer, start, finish, ~U[2027-01-31 12:00:00Z])
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    account = Repo.get!(Account, context.user.tenant_id)
    assert account.period_start == start
    assert account.period_end == finish

    for grant <- Repo.all(from g in Grant, where: g.tenant_id == ^context.user.tenant_id) do
      assert grant.starts_at == start
      assert grant.expires_at == finish
    end
  end

  test "annual monthly subdivisions retain the original leap-day billing anchor", context do
    {checkout, customer} = checkout(context, "pro_annual")
    start = ~U[2025-02-28 12:00:00.000000Z]
    finish = ~U[2026-02-28 12:00:00.000000Z]
    anchor = ~U[2024-02-29 12:00:00Z]
    sub = subscription_period(checkout, customer, start, finish, anchor)
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))

    grants =
      Repo.all(
        from g in Grant,
          where: g.tenant_id == ^context.user.tenant_id and g.kind == "allowance",
          order_by: g.starts_at
      )

    assert length(grants) == 12
    assert hd(grants).starts_at == start
    assert hd(grants).expires_at == ~U[2025-03-29 12:00:00.000000Z]
    assert Enum.at(grants, 1).expires_at == ~U[2025-04-29 12:00:00.000000Z]
    assert List.last(grants).expires_at == finish

    for [left, right] <- Enum.chunk_every(grants, 2, 1, :discard),
        do: assert(left.expires_at == right.starts_at)
  end

  test "a delayed cancellation for the old subscription preserves the paid replacement",
       context do
    {checkout_a, customer} = checkout(context, "pro_monthly")
    sub_a = Fixture.subscription(checkout_a, customer)
    mirror(context, sub_a)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub_a)))
    canceled_a = Map.put(sub_a, "status", "canceled")
    mirror(context, canceled_a)
    {checkout_b, customer} = checkout(context, "pro_monthly")
    sub_b = Fixture.subscription(checkout_b, customer)
    mirror(context, sub_b)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub_b)))
    assert Repo.get!(Customer, customer.tenant_id).current_subscription_id == sub_b["id"]
    assert {:ok, :processed} = deliver(Fixture.event("customer.subscription.updated", sub_a))
    assert Repo.get!(Subscription, sub_a["id"]).status == "canceled"
    assert Repo.get!(Account, customer.tenant_id).plan == :pro

    assert {:ok, _} =
             Usage.reserve(customer.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    mirror(context, Map.put(sub_b, "status", "canceled"))
    assert Repo.get!(Account, customer.tenant_id).plan == :free
  end

  test "pending subscriptions remain reserved until verified expiration or a terminal mirror",
       context do
    {pending, customer} = checkout(context, "pro_monthly")
    assert {:error, :subscription_pending} = Billing.checkout(context.scope, "pro_annual")
    checkout(context, "starter")

    pending
    |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1, :hour))
    |> Repo.update!()

    assert {:error, :subscription_pending} = Billing.checkout(context.scope, "pro_annual")

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.expired", Fixture.session(pending, customer))
             )

    {completed, customer} = checkout(context, "pro_annual")

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.completed", Fixture.session(completed, customer))
             )

    assert {:error, :subscription_pending} = Billing.checkout(context.scope, "pro_monthly")

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.expired", Fixture.session(completed, customer))
             )

    assert {:error, :subscription_pending} = Billing.checkout(context.scope, "pro_monthly")
    sub = Fixture.subscription(completed, customer)
    mirror(context, sub)
    assert {:error, :subscription_exists} = Billing.checkout(context.scope, "pro_monthly")
    mirror(context, Map.put(sub, "status", "incomplete_expired"))
    assert {:ok, _} = Billing.checkout(context.scope, "pro_monthly")
  end

  test "concurrent subscription checkouts reserve one session across independent transactions", %{
    state: state
  } do
    alias Ecto.Adapters.SQL.Sandbox
    user = Sandbox.unboxed_run(Repo, fn -> unconfirmed_user_fixture() end)
    on_exit(fn -> cleanup_unboxed([user], []) end)
    parent = self()
    supervisor = start_supervised!(Task.Supervisor)

    tasks =
      for key <- ["pro_monthly", "pro_annual"] do
        Task.Supervisor.async_nolink(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, {:ready, self()})

            receive do
              :go -> Billing.checkout(Scope.for_user(user), key)
            end
          end)
        end)
      end

    for _ <- tasks, do: assert_receive({:ready, _}, to_timeout(second: 5))
    for task <- tasks, do: send(task.pid, :go)
    results = Enum.map(tasks, &Task.await(&1, to_timeout(second: 5)))
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :subscription_pending} in results

    assert Agent.get(state, fn data ->
             Enum.count(data.requests, fn {_, path, _, _} -> path == "/v1/checkout/sessions" end)
           end) == 1

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.aggregate(from(c in Checkout, where: c.tenant_id == ^user.tenant_id), :count) ==
               1
    end)
  end

  test "late founder payment uses the invitation deadline for grants and renewal", context do
    invited =
      DateTime.utc_now(:second) |> DateTime.add(-40, :day) |> Map.put(:microsecond, {0, 6})

    assert {:ok, founder} = Billing.invite_founder(context.user, "founding_pro", invited)
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    stored = Repo.get!(Invoice, invoice["id"])
    finish = DateTime.shift(founder.starts_at, month: 12)
    assert stored.service_start == DateTime.add(invited, 30, :day)
    assert stored.service_end == finish
    assert Repo.get!(Subscription, sub["id"]).renewal_at == finish

    grants =
      Repo.all(
        from g in Grant,
          where: g.tenant_id == ^context.user.tenant_id and g.kind == "allowance",
          order_by: g.starts_at
      )

    assert hd(grants).starts_at == founder.starts_at
    assert List.last(grants).expires_at == finish
    assert Repo.get!(Account, context.user.tenant_id).period_start == founder.starts_at
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)

    assert {"POST", "/v1/subscriptions/" <> _, headers, form} =
             hd(Agent.get(context.state, & &1.requests))

    assert form["trial_end"] == Integer.to_string(DateTime.to_unix(finish))
    assert form["proration_behavior"] == "none"

    assert {"idempotency-key", "founder-renewal:#{sub["id"]}:#{DateTime.to_unix(finish)}"} in headers

    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    assert length(Usage.entries(context.user.tenant_id)) == 24

    renewal_sub =
      subscription_period(checkout, customer, finish, DateTime.shift(finish, month: 12), finish)

    mirror(context, renewal_sub)

    assert {:ok, :processed} =
             deliver(
               Fixture.event(
                 "invoice.paid",
                 Fixture.invoice(renewal_sub, %{"id" => "in_renewal"})
               )
             )

    renewed = Repo.get!(Invoice, "in_renewal")
    assert renewed.service_start == finish
    assert renewed.service_end == DateTime.shift(founder.starts_at, month: 24)
    assert length(Usage.entries(context.user.tenant_id)) == 48
    assert Repo.get!(Account, context.user.tenant_id).period_start == founder.starts_at

    assert {:ok, _} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "first login after payment reschedules the founder year and its renewal", context do
    user = unconfirmed_user_fixture()
    context = %{context | user: user, scope: Scope.for_user(user)}
    invited = DateTime.utc_now() |> DateTime.add(-5, :day)
    assert {:ok, founder} = Billing.invite_founder(user, "founding_pro", invited)
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    assert Decimal.equal?(Usage.balance(user.tenant_id), 0)
    assert Repo.get!(Invoice, invoice["id"]).service_start == founder.starts_at
    assert {:ok, _} = Accounts.login_user_by_magic_link(magic_token(user))
    founder = Repo.get!(Founder, founder.id)
    stored = Repo.get!(Invoice, invoice["id"])
    assert stored.service_start == founder.first_login_at
    assert stored.service_end == DateTime.shift(founder.starts_at, month: 12)
    assert_enqueued(worker: RenewalJob, args: %{subscription_id: sub["id"]}, queue: :default)
    assert :ok = perform_job(RenewalJob, %{subscription_id: sub["id"]})
    assert Repo.get!(Subscription, sub["id"]).renewal_at == stored.service_end
    assert Repo.get!(Account, user.tenant_id).period_start == founder.starts_at
    assert Decimal.equal?(Usage.balance(user.tenant_id), 750)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    assert length(Usage.entries(user.tenant_id)) == 24
    original_start = stored.service_start
    assert {:ok, _} = Accounts.login_user_by_magic_link(magic_token(user))
    assert Repo.get!(Invoice, invoice["id"]).service_start == original_start
    start = DateTime.truncate(stored.service_end, :second)
    finish = DateTime.shift(start, month: 12)
    renewal_sub = subscription_period(checkout, customer, start, finish, start)
    mirror(context, renewal_sub)

    assert {:ok, :processed} =
             deliver(
               Fixture.event(
                 "invoice.paid",
                 Fixture.invoice(renewal_sub, %{"id" => "in_after_login_renewal"})
               )
             )

    assert Repo.get!(Invoice, "in_after_login_renewal").service_end ==
             Map.put(finish, :microsecond, {0, 6})
  end

  test "founder login adjusts the paid term without reactivating a canceled subscription",
       context do
    user = unconfirmed_user_fixture()
    context = %{context | user: user, scope: Scope.for_user(user)}

    assert {:ok, founder} =
             Billing.invite_founder(
               user,
               "founding_pro",
               DateTime.add(DateTime.utc_now(), -5, :day)
             )

    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    mirror(context, Map.put(sub, "status", "canceled"))
    assert {:ok, _} = Accounts.login_user_by_magic_link(magic_token(user))
    founder = Repo.get!(Founder, founder.id)
    assert Repo.get!(Invoice, invoice["id"]).service_start == founder.starts_at
    assert Repo.get!(Account, user.tenant_id).plan == :free

    assert {:error, :read_only} =
             Usage.reserve(user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "a failed founder renewal update rolls back the paid term and can retry", context do
    assert {:ok, _} =
             Billing.invite_founder(
               context.user,
               "founding_pro",
               DateTime.add(DateTime.utc_now(), -40, :day)
             )

    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    event = Fixture.event("invoice.paid", Fixture.invoice(sub))
    config = Stripe.config()

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(503)
      |> Req.Test.json(%{"error" => %{"message" => "unavailable"}})
    end)

    Application.put_env(:clay, :stripe, Keyword.put(config, :plug, {Req.Test, __MODULE__}))
    assert {:error, :stripe_unavailable} = deliver(event)
    assert event_count(event["id"]) == 0
    assert Repo.get(Invoice, event["data"]["object"]["id"]) == nil
    refute Repo.get_by!(Founder, checkout_id: checkout.id).paid
    assert Repo.get(Account, context.user.tenant_id) == nil
    Application.put_env(:clay, :stripe, config)
    assert {:ok, :processed} = deliver(event)
    assert length(Usage.entries(context.user.tenant_id)) == 24
  end

  test "the zero-value invoice from founder renewal alignment grants nothing", context do
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub, %{"total" => 0})
    assert {:ok, :unpaid} = deliver(Fixture.event("invoice.paid", invoice))
    assert Repo.get(Invoice, invoice["id"]) == nil
    assert Repo.get(Account, context.user.tenant_id) == nil
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 0)
    assert Billing.founder_seats("founding_pro") == %{sold: 0, reserved: 1}
  end

  test "Stripe failure cannot block browser login and renewal alignment retries separately",
       context do
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    old_renewal = Repo.get!(Subscription, sub["id"]).renewal_at
    token = magic_token(context.user)
    config = Stripe.config()
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, {:stripe_request, conn.method})

      case conn.method do
        "GET" -> Req.Test.json(conn, sub)
        "POST" -> Plug.Conn.send_resp(conn, 503, "unavailable")
      end
    end)

    Application.put_env(:clay, :stripe, Keyword.put(config, :plug, {Req.Test, __MODULE__}))
    conn = post(context.conn, "/users/log-in", %{"user" => %{"token" => token}})
    assert redirected_to(conn) == "/"
    assert get_session(conn, :user_token)
    refute_received {:stripe_request, _}
    founder = Repo.get_by!(Founder, checkout_id: checkout.id)
    assert founder.starts_at == founder.first_login_at
    assert Repo.get!(Invoice, invoice["id"]).service_start == founder.starts_at
    assert Repo.get!(Account, context.user.tenant_id).period_start == founder.starts_at
    assert Decimal.equal?(Usage.balance(context.user.tenant_id), 750)
    assert_enqueued(worker: RenewalJob, args: %{subscription_id: sub["id"]}, queue: :default)
    assert {:error, :stripe_unavailable} = perform_job(RenewalJob, %{subscription_id: sub["id"]})
    assert_received {:stripe_request, "GET"}
    assert_received {:stripe_request, "POST"}
    assert Repo.get!(Subscription, sub["id"]).renewal_at == old_renewal
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
    Application.put_env(:clay, :stripe, config)
    assert :ok = perform_job(RenewalJob, %{subscription_id: sub["id"]})

    assert Repo.get!(Subscription, sub["id"]).renewal_at ==
             DateTime.shift(founder.starts_at, month: 12)

    requests = Agent.get(context.state, &length(&1.requests))
    assert :ok = perform_job(RenewalJob, %{subscription_id: sub["id"]})
    assert Agent.get(context.state, &length(&1.requests)) == requests + 1
    assert length(Usage.entries(context.user.tenant_id)) == 24
  end

  test "an incomplete mirror preserves the payable checkout until verified expiration", context do
    {pending, customer} = checkout(context, "pro_monthly")
    sub = Fixture.subscription(pending, customer, %{"status" => "incomplete"})
    mirror(context, sub)
    assert Repo.get!(Checkout, pending.id).state == "pending"
    assert {:error, :subscription_pending} = Billing.checkout(context.scope, "pro_annual")

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.completed", Fixture.session(pending, customer))
             )

    assert {:error, :subscription_pending} = Billing.checkout(context.scope, "pro_annual")
    mirror(context, Map.put(sub, "status", "incomplete_expired"))
    assert {:ok, _} = Billing.checkout(context.scope, "pro_annual")
  end

  test "an incomplete mirror cannot retain a verified expired checkout", context do
    {pending, customer} = checkout(context, "pro_monthly")
    mirror(context, Fixture.subscription(pending, customer, %{"status" => "incomplete"}))

    assert {:ok, :processed} =
             deliver(
               Fixture.event("checkout.session.expired", Fixture.session(pending, customer))
             )

    assert {:ok, _} = Billing.checkout(context.scope, "pro_annual")
  end

  test "a paid invoice ahead of the active mirror verifies current state, activates and aligns",
       context do
    assert {:ok, _} =
             Billing.invite_founder(
               context.user,
               "founding_pro",
               DateTime.add(DateTime.utc_now(), -40, :day)
             )

    {checkout, customer} = checkout(context, "founding_pro")
    incomplete = Fixture.subscription(checkout, customer, %{"status" => "incomplete"})
    mirror(context, incomplete)
    active = Map.put(incomplete, "status", "active")
    Agent.update(context.state, &put_in(&1, [:subscriptions, active["id"]], active))
    event = Fixture.event("invoice.paid", Fixture.invoice(active))
    assert {:ok, :processed} = deliver(event)
    sub = Repo.get!(Subscription, active["id"])
    assert sub.status == "active"
    assert sub.renewal_at == Repo.get!(Invoice, event["data"]["object"]["id"]).service_end
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro

    assert {:ok, _} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    mirror(context, active)
    assert {:ok, :duplicate} = deliver(event)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", event["data"]["object"]))
    assert length(Usage.entries(context.user.tenant_id)) == 25
  end

  test "an invoice retries without effects while the verified subscription is still incomplete",
       context do
    {checkout, customer} = checkout(context, "founding_pro")
    incomplete = Fixture.subscription(checkout, customer, %{"status" => "incomplete"})
    mirror(context, incomplete)
    event = Fixture.event("invoice.paid", Fixture.invoice(incomplete))
    assert {:error, :subscription_not_ready} = deliver(event)
    assert event_count(event["id"]) == 0
    assert Repo.get(Invoice, event["data"]["object"]["id"]) == nil
    assert Repo.get(Account, context.user.tenant_id) == nil
    refute Repo.get_by!(Founder, checkout_id: checkout.id).paid

    Agent.update(
      context.state,
      &put_in(&1, [:subscriptions, incomplete["id"]], Map.put(incomplete, "status", "active"))
    )

    assert {:ok, :processed} = deliver(event)
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro
    assert Repo.get!(Subscription, incomplete["id"]).renewal_at
  end

  test "a distinct invoice replay completes outstanding founder alignment without new grants",
       context do
    assert {:ok, _} =
             Billing.invite_founder(
               context.user,
               "founding_pro",
               DateTime.add(DateTime.utc_now(), -40, :day)
             )

    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    Repo.get!(Subscription, sub["id"]) |> Ecto.Changeset.change(renewal_at: nil) |> Repo.update!()
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))

    assert Repo.get!(Subscription, sub["id"]).renewal_at ==
             Repo.get!(Invoice, invoice["id"]).service_end

    assert length(Usage.entries(context.user.tenant_id)) == 24
  end

  test "an active mirror repairs an already recorded paid founder invoice", context do
    assert {:ok, _} =
             Billing.invite_founder(
               context.user,
               "founding_pro",
               DateTime.add(DateTime.utc_now(), -40, :day)
             )

    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    event = Fixture.event("invoice.paid", Fixture.invoice(sub))
    assert {:ok, :processed} = deliver(event)
    stored = Repo.get!(Subscription, sub["id"])
    stored |> Ecto.Changeset.change(status: "incomplete", renewal_at: nil) |> Repo.update!()

    assert {:ok, _} =
             Usage.configure_account(
               context.user.tenant_id,
               :free,
               stored.period_start,
               stored.period_end
             )

    mirror(context, sub)
    assert {:ok, :duplicate} = deliver(event)
    assert Repo.get!(Subscription, sub["id"]).renewal_at
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro
    assert length(Usage.entries(context.user.tenant_id)) == 24

    assert {:ok, _} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "a queued renewal checks current cancellation before changing the subscription", context do
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", Fixture.invoice(sub)))
    old_renewal = Repo.get!(Subscription, sub["id"]).renewal_at
    assert {:ok, _} = Accounts.login_user_by_magic_link(magic_token(context.user))
    assert_enqueued(worker: RenewalJob, args: %{subscription_id: sub["id"]})

    Agent.update(
      context.state,
      &put_in(&1, [:subscriptions, sub["id"]], Map.put(sub, "status", "canceled"))
    )

    assert :ok = perform_job(RenewalJob, %{subscription_id: sub["id"]})
    assert Repo.get!(Subscription, sub["id"]).status == "canceled"
    assert Repo.get!(Subscription, sub["id"]).renewal_at == old_renewal
    assert Repo.get!(Account, context.user.tenant_id).plan == :free

    assert {:error, :read_only} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)
  end

  test "a slow renewal request cannot block login and retries a term changed in flight",
       context do
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    Repo.get!(Subscription, sub["id"]) |> Ecto.Changeset.change(renewal_at: nil) |> Repo.update!()
    config = Stripe.config()
    parent = self()

    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(config, :plug, fn conn ->
        case conn.method do
          "GET" ->
            Req.Test.json(conn, sub)

          "POST" ->
            send(parent, {:renewal_waiting, self()})

            receive do
              :continue -> :ok
            end

            {:ok, body, conn} = Plug.Conn.read_body(conn)
            form = URI.decode_query(body)
            Req.Test.json(conn, Map.put(sub, "trial_end", String.to_integer(form["trial_end"])))
        end
      end)
    )

    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        perform_job(RenewalJob, %{subscription_id: sub["id"]})
      end)

    assert_receive {:renewal_waiting, worker}, to_timeout(second: 5)
    token = magic_token(context.user)
    conn = post(context.conn, "/users/log-in", %{"user" => %{"token" => token}})
    assert redirected_to(conn) == "/"
    assert get_session(conn, :user_token)
    assert_enqueued(worker: RenewalJob, args: %{subscription_id: sub["id"]})
    send(worker, :continue)
    assert {:error, :renewal_changed} = Task.await(task, to_timeout(second: 5))
    Application.put_env(:clay, :stripe, config)
    assert :ok = perform_job(RenewalJob, %{subscription_id: sub["id"]})

    assert Repo.get!(Subscription, sub["id"]).renewal_at ==
             Repo.get!(Invoice, invoice["id"]).service_end
  end

  test "a delayed renewal GET cannot overwrite a newer active webhook and the stored job retries",
       context do
    {checkout, customer} = checkout(context, "founding_pro")
    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)
    assert {:ok, :processed} = deliver(Fixture.event("invoice.paid", invoice))
    assert {:ok, _} = Accounts.login_user_by_magic_link(magic_token(context.user))
    [job] = all_enqueued(worker: RenewalJob, args: %{subscription_id: sub["id"]})
    mirror(context, sub)
    before_fetch = Repo.get!(Subscription, sub["id"])
    assert before_fetch.renewal_at == Repo.get!(Invoice, invoice["id"]).service_end
    config = Stripe.config()
    parent = self()

    Agent.update(
      context.state,
      &put_in(&1, [:subscriptions, sub["id"]], Map.put(sub, "status", "unpaid"))
    )

    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(config, :plug, fn conn ->
        if conn.method == "GET" and self() != parent do
          response = Agent.get(context.state, &Map.fetch!(&1.subscriptions, sub["id"]))
          send(parent, {:subscription_captured, self(), response["status"]})

          receive do
            :release -> :ok
          end

          Req.Test.json(conn, response)
        else
          Fixture.call(conn, context.state)
        end
      end)
    )

    supervisor = start_supervised!(Task.Supervisor)
    task = Task.Supervisor.async_nolink(supervisor, fn -> Oban.drain_queue(queue: :default) end)
    assert_receive {:subscription_captured, worker, "unpaid"}, to_timeout(second: 5)
    Agent.update(context.state, &put_in(&1, [:subscriptions, sub["id"]], sub))

    event =
      Fixture.event("customer.subscription.updated", sub, %{
        "created" => before_fetch.event_created
      })

    assert {:ok, :processed} = deliver(event)
    reconciled = Repo.get!(Subscription, sub["id"])
    assert reconciled.revision == before_fetch.revision + 1
    assert reconciled.event_created == before_fetch.event_created
    assert reconciled.status == "active"
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro
    send(worker, :release)
    assert %{failure: 1, success: 0} = Task.await(task, to_timeout(second: 5))
    retryable = Repo.get!(Oban.Job, job.id)
    assert retryable.state == "retryable"
    assert retryable.attempt == 1
    assert Enum.any?(retryable.errors, &String.contains?(&1["error"], "subscription_changed"))
    assert Repo.get!(Subscription, sub["id"]).revision == reconciled.revision
    assert Repo.get!(Subscription, sub["id"]).status == "active"
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro

    assert Repo.get!(Subscription, sub["id"]).renewal_at ==
             Repo.get!(Invoice, invoice["id"]).service_end

    assert length(Usage.entries(context.user.tenant_id)) == 24

    assert {:ok, _} =
             Usage.reserve(context.user.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    Application.put_env(:clay, :stripe, config)
    assert %{failure: 0, success: 1} = Oban.drain_queue(queue: :default, with_scheduled: true)
    completed = Repo.get!(Oban.Job, job.id)
    assert completed.state == "completed"
    assert completed.attempt == 2
    assert Repo.get!(Subscription, sub["id"]).status == "active"
    assert Repo.get!(Account, context.user.tenant_id).plan == :pro
    assert length(Usage.entries(context.user.tenant_id)) == 25
  end

  defp subscription_period(checkout, customer, start, finish, anchor) do
    Fixture.subscription(checkout, customer, %{"billing_cycle_anchor" => DateTime.to_unix(anchor)})
    |> put_in(["items", "data", Access.at(0), "current_period_start"], DateTime.to_unix(start))
    |> put_in(["items", "data", Access.at(0), "current_period_end"], DateTime.to_unix(finish))
  end

  defp cleanup_unboxed(users, events) do
    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      Repo.transaction(fn ->
        for user <- users do
          for table <-
                ~w(ledger_entries usage_grants usage_accounts billing_invoices subscriptions billing_founders billing_checkouts billing_customers) do
            Repo.query!("DELETE FROM public." <> table <> " WHERE tenant_id = $1", [
              Ecto.UUID.dump!(user.tenant_id)
            ])
          end

          Repo.query!("DELETE FROM public.users_tokens WHERE user_id = $1", [
            Ecto.UUID.dump!(user.id)
          ])

          Repo.delete!(Repo.get!(Clay.Accounts.User, user.id))
          Repo.delete!(Repo.get!(Clay.Accounts.Tenant, user.tenant_id))
        end

        for id <- events, do: Repo.delete_all(from(e in "billing_events", where: e.id == ^id))
      end)
    end)
  end

  defp checkout(context, key) do
    assert {:ok, %{id: id}} = Billing.checkout(context.scope, key)
    {Repo.get_by!(Checkout, stripe_id: id), Repo.get!(Customer, context.scope.tenant_id)}
  end

  defp mirror(context, sub) do
    Agent.update(context.state, &put_in(&1, [:subscriptions, sub["id"]], sub))
    assert {:ok, :processed} = deliver(Fixture.event("customer.subscription.created", sub))
  end

  defp deliver(event) do
    body = Jason.encode!(event)
    Billing.receive_webhook(body, Fixture.sign(body))
  end

  defp webhook(conn, body, signature) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("stripe-signature", signature)
    |> post("/webhooks/stripe", body)
  end

  defp event_count(id),
    do: Repo.aggregate(from(e in "billing_events", where: e.id == ^id), :count)

  defp magic_token(user) do
    extract_user_token(&Accounts.deliver_login_instructions(user, &1))
  end

  test "checkout identity and invoice shape errors keep their exact reasons", context do
    {checkout, customer} = checkout(context, "pro_monthly")
    session = Fixture.session(checkout, customer)

    assert {:error, :invalid_checkout} =
             deliver(Fixture.event("checkout.session.completed", %{session | "id" => "cs_wrong"}))

    assert {:error, :invalid_checkout} =
             deliver(Fixture.event("checkout.session.expired", %{session | "id" => "cs_wrong"}))

    sub = Fixture.subscription(checkout, customer)
    mirror(context, sub)
    invoice = Fixture.invoice(sub)

    assert {:error, :invalid_invoice} =
             deliver(Fixture.event("invoice.paid", put_in(invoice, ["lines", "data"], [])))

    assert {:error, :invalid_invoice} =
             deliver(Fixture.event("invoice.paid", %{invoice | "status" => "draft"}))
  end

  test "Stripe refuses a successful live-mode response" do
    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(Stripe.config(), :plug, fn conn ->
        Req.Test.json(conn, %{"livemode" => true})
      end)
    )

    assert {:error, :live_mode_forbidden} = Stripe.request(:get, "/customers/cus_test")
  end
end
