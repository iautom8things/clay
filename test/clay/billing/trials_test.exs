defmodule Clay.Billing.TrialsTest do
  # shared: application config billing_trial, stripe, Clay.Turnstile is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo
  import Ecto.Query
  import Clay.AccountsFixtures
  import Swoosh.TestAssertions
  alias Clay.{Accounts, Allowance, Billing, Repo, Retention, Usage}
  alias Clay.Accounts.{Scope, Tenant}
  alias Clay.Billing.{Customer, Stripe, Trial, TrialMail, Trials, TrialSignals, TrialWaitlist}
  alias Clay.BillingFixtures, as: Fixture
  alias Clay.Usage.Account

  setup do
    original = Stripe.config()
    trial_config = Application.fetch_env!(:clay, :billing_trial)
    turnstile = Application.get_env(:clay, Clay.Turnstile)

    state =
      start_supervised!({Agent, fn -> %{requests: [], subscriptions: %{}, intents: %{}} end})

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
      Req.Test.json(conn, %{"success" => true, "action" => "trial", "hostname" => "fixture.local"})
    end)

    Application.put_env(:clay, Clay.Turnstile,
      site_key: "fixture",
      secret_key: "fixture",
      hostname: "fixture.local",
      request_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      Application.put_env(:clay, :stripe, original)
      Application.put_env(:clay, :billing_trial, trial_config)

      if turnstile,
        do: Application.put_env(:clay, Clay.Turnstile, turnstile),
        else: Application.delete_env(:clay, Clay.Turnstile)
    end)

    %{state: state}
  end

  test "the browser starts a card check that saves a card and charges nothing", context do
    user = user_fixture()

    conn =
      context.conn
      |> log_in_user(user)
      |> Map.put(:remote_ip, ip())
      |> post("/billing/trial", %{"cf-turnstile-response" => "fixture"})

    assert redirected_to(conn) == "https://checkout.stripe.com/c/pay/test"
    trial = Repo.get_by!(Trial, tenant_id: user.tenant_id)
    assert trial.state == :pending
    assert trial.terms["credits"] == "125"

    assert {"POST", "/v1/checkout/sessions", headers, form} =
             Agent.get(context.state, &hd(&1.requests))

    assert form["mode"] == "setup"
    assert form["metadata[trial_id]"] == trial.id
    assert form["setup_intent_data[metadata][trial_id]"] == trial.id
    assert form["payment_method_types[0]"] == "card"
    assert form["customer"] == Repo.get!(Customer, user.tenant_id).stripe_id
    refute Map.has_key?(form, "line_items[0][price]")
    assert URI.parse(form["success_url"]).query =~ "trial=1"
    assert {"stripe-version", "2025-06-30.basil"} in headers

    assert Decimal.equal?(Usage.balance(user.tenant_id), 0)
    assert Repo.get(Account, user.tenant_id) == nil

    returned =
      conn
      |> recycle()
      |> log_in_user(user)
      |> put_req_header("accept", "text/html")
      |> get("/billing/return?trial=1")

    assert redirected_to(returned) == "/usage"
  end

  test "a verified card starts a capped one-project trial once, with a day-11 reminder",
       context do
    %{scope: scope, trial: trial} = start(context)
    event = completed(context, trial, Fixture.card())
    body = Jason.encode!(event)
    assert json_response(webhook(context.conn, body), 200)["received"]
    assert json_response(webhook(context.conn, body), 200)["received"]

    trial = Repo.get!(Trial, trial.id)
    assert trial.state == :active
    assert DateTime.diff(trial.ends_at, trial.starts_at, :day) == 14
    assert Decimal.equal?(Usage.balance(scope.tenant_id), 125)

    account = Repo.get!(Account, scope.tenant_id)
    assert account.plan == :trial
    assert account.project_limit == 1
    assert account.period_end == trial.ends_at
    refute Allowance.snapshot(scope).read_only?

    reminder_at = DateTime.add(trial.starts_at, 11, :day)

    assert_enqueued(
      worker: TrialMail,
      args: %{trial_id: trial.id, kind: "reminder"},
      scheduled_at: reminder_at
    )

    refute_enqueued(worker: TrialMail, args: %{trial_id: trial.id, kind: "started"})

    assert {:ok, :ignored} = deliver(completed(context, trial, Fixture.card()))
    assert Decimal.equal?(Usage.balance(scope.tenant_id), 125)

    assert {:error, :trial_used} = Trials.start(scope, ip())
  end

  test "the trial ends read-only and grants nothing more", context do
    %{scope: scope, trial: trial} = start(context)
    assert {:ok, :active} = deliver(completed(context, trial, Fixture.card()))
    past = DateTime.add(DateTime.utc_now(), -15, :day)
    ended = DateTime.add(DateTime.utc_now(), -1, :day)

    Repo.update_all(Trial, set: [starts_at: past, ends_at: ended])

    Repo.update_all(Account, set: [period_start: past, period_end: ended])
    Repo.update_all(Usage.Grant, set: [starts_at: past, expires_at: ended])
    flush_emails()

    assert Allowance.snapshot(scope).read_only?

    assert {:error, :read_only} =
             Usage.reserve(scope.tenant_id, Ecto.UUID.generate(), Ecto.UUID.generate(), 1)

    assert {:cancel, :trial_not_active} =
             perform_job(TrialMail, %{trial_id: trial.id, kind: "reminder"})

    assert_no_email_sent()
  end

  test "the reminder emails the end date and what is left", context do
    %{scope: scope, trial: trial} = start(context)
    assert {:ok, :active} = deliver(completed(context, trial, Fixture.card()))
    trial = Repo.get!(Trial, trial.id)
    flush_emails()

    assert :ok = perform_job(TrialMail, %{trial_id: trial.id, kind: "reminder"})

    assert_email_sent(fn email ->
      assert email.to == [{"", scope.user.email}]
      assert email.subject == "Your Clay trial ends #{Calendar.strftime(trial.ends_at, "%B %-d")}"
      assert email.text_body =~ "125 credits left"
      assert email.text_body =~ "Nothing is charged automatically"
    end)
  end

  test "prepaid cards, reused cards and reused emails cannot start a trial", context do
    %{scope: scope, trial: trial} = start(context)

    assert {:ok, :refused} =
             deliver(completed(context, trial, Fixture.card(%{"funding" => "prepaid"})))

    assert %Trial{state: :refused, reason: "prepaid_card"} = Repo.get!(Trial, trial.id)
    assert Repo.get(Account, scope.tenant_id) == nil
    assert {:error, :trial_used} = Trials.start(scope, ip())

    card = Fixture.card()
    first = start(context)
    assert {:ok, :active} = deliver(completed(context, first.trial, card))
    second = start(context)
    assert {:ok, :refused} = deliver(completed(context, second.trial, card))
    assert %Trial{reason: "card_used"} = Repo.get!(Trial, second.trial.id)
    assert Decimal.equal?(Usage.balance(second.scope.tenant_id), 0)

    [local, domain] = String.split(first.scope.user.email, "@")
    alias_user = user_fixture(email: String.upcase(local) <> "+again@" <> domain)
    requests = Agent.get(context.state, &length(&1.requests))
    assert {:error, :trial_used} = Trials.start(Scope.for_user(alias_user), ip())
    assert Agent.get(context.state, &length(&1.requests)) == requests
    assert Repo.get_by(Trial, tenant_id: alias_user.tenant_id) == nil

    n = System.unique_integer([:positive])
    gmail = user_fixture(email: "trialperson#{n}@gmail.com")
    assert {:ok, _} = Trials.start(Scope.for_user(gmail), ip())
    dotted = user_fixture(email: "Trial.Person#{n}+x@googlemail.com")
    assert {:error, :trial_used} = Trials.start(Scope.for_user(dotted), ip())
  end

  test "deleting the account does not reset the one-trial rule", context do
    %{scope: scope, trial: trial} = start(context)
    card = Fixture.card()
    assert {:ok, :active} = deliver(completed(context, trial, card))

    assert {:ok, _} = Accounts.delete_account(scope)

    Repo.get!(Tenant, scope.tenant_id)
    |> Ecto.Changeset.change(purge_after: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()

    assert {:ok, :deleted} = Retention.purge(scope.tenant_id, [])
    assert Repo.get(Trial, trial.id) == nil

    again = user_fixture(email: scope.user.email)
    assert {:error, :trial_used} = Trials.start(Scope.for_user(again), ip())

    other = start(context)
    assert {:ok, :refused} = deliver(completed(context, other.trial, card))
    assert %Trial{reason: "card_used"} = Repo.get!(Trial, other.trial.id)
  end

  test "high-risk signals require a $1 charge whose Radar score decides", context do
    shared = ip()
    %{trial: earlier} = start(context, shared)
    assert {:ok, :active} = deliver(completed(context, earlier, Fixture.card()))

    %{scope: scope, trial: trial} = start(context, shared)

    assert {:ok, :verification_required} =
             deliver(completed(context, trial, Fixture.card()))

    assert Repo.get(Account, scope.tenant_id) == nil
    assert {:ok, _} = Trials.start(scope, shared)

    assert {"POST", "/v1/checkout/sessions", _, form} = Agent.get(context.state, &hd(&1.requests))
    assert form["mode"] == "payment"
    assert form["line_items[0][price]"] == "price_test_trial_verification"
    assert form["payment_intent_data[metadata][trial_id]"] == trial.id

    trial = Repo.get!(Trial, trial.id)
    card = Fixture.card()

    assert {:ok, :refused} =
             deliver(
               paid(context, trial, card, %{"risk_score" => 80, "risk_level" => "elevated"})
             )

    assert %Trial{reason: "risk", risk_score: 80} = Repo.get!(Trial, trial.id)
    assert Decimal.equal?(Usage.balance(scope.tenant_id), 0)
    assert {"POST", "/v1/refunds", headers, form} = Agent.get(context.state, &hd(&1.requests))
    assert "pi_" <> _ = intent = form["payment_intent"]
    assert {"idempotency-key", "trial-refund:" <> intent} in headers

    %{scope: scope, trial: trial} = start(context)
    no_cvc = Fixture.card(%{"checks" => %{"cvc_check" => "unavailable"}})
    assert {:ok, :verification_required} = deliver(completed(context, trial, no_cvc))
    assert {:ok, _} = Trials.start(scope, ip())
    trial = Repo.get!(Trial, trial.id)
    payer = Fixture.card()

    assert {:ok, :active} =
             deliver(paid(context, trial, payer, %{"risk_score" => 12, "risk_level" => "normal"}))

    assert %Trial{state: :active, risk_score: 12} = Repo.get!(Trial, trial.id)
    assert Decimal.equal?(Usage.balance(scope.tenant_id), 125)
    assert {"POST", "/v1/refunds", _, _} = Agent.get(context.state, &hd(&1.requests))

    for reused <- [no_cvc, payer] do
      other = start(context)
      assert {:ok, :refused} = deliver(completed(context, other.trial, reused))
      assert %Trial{reason: "card_used"} = Repo.get!(Trial, other.trial.id)
    end
  end

  test "every paid $1 check is refunded, even one paid after the trial moved on", context do
    %{scope: scope, trial: trial} = verification_required(context)
    first = paid(context, trial, Fixture.card(), %{"risk_score" => 5, "risk_level" => "normal"})
    second = paid(context, trial, Fixture.card(), %{"risk_score" => 5, "risk_level" => "normal"})

    assert {:ok, :active} = deliver(first)
    assert {:ok, :refunded} = deliver(second)

    assert refunds(context) == [
             second["data"]["object"]["payment_intent"],
             first["data"]["object"]["payment_intent"]
           ]

    assert Decimal.equal?(Usage.balance(scope.tenant_id), 125)
  end

  test "a charge Stripe already refunded is not refunded again", context do
    %{trial: trial} = verification_required(context)
    customer = Repo.get!(Customer, trial.tenant_id)
    outcome = %{"risk_score" => 5, "risk_level" => "normal"}
    intent = Fixture.payment_intent(trial.id, Fixture.card(), outcome, %{"refunded" => true})
    Agent.update(context.state, &put_in(&1, [:intents, intent["id"]], intent))

    event =
      Fixture.event(
        "checkout.session.completed",
        Fixture.trial_session(trial, customer, %{
          "mode" => "payment",
          "payment_intent" => intent["id"],
          "payment_status" => "paid"
        })
      )

    assert {:ok, :active} = deliver(event)
    assert refunds(context) == []
  end

  test "Radar's highest risk level refuses whatever the score, and no outcome refuses too",
       context do
    %{trial: trial} = verification_required(context)

    assert {:ok, :refused} =
             deliver(
               paid(context, trial, Fixture.card(), %{
                 "risk_score" => 3,
                 "risk_level" => "highest"
               })
             )

    assert %Trial{reason: "risk", risk_score: 3} = Repo.get!(Trial, trial.id)

    %{trial: trial} = verification_required(context)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn -> deliver(paid(context, trial, Fixture.card(), nil)) end)

    assert {:ok, :refused} = result
    assert log =~ "trial_charge_without_outcome"
    assert %Trial{reason: "card_unverified"} = Repo.get!(Trial, trial.id)
    assert length(refunds(context)) == 2
  end

  test "a browser that asked for another trial needs the $1 check, from any network",
       context do
    first = user_fixture()

    conn =
      context.conn
      |> log_in_user(first)
      |> Map.put(:remote_ip, ip())
      |> post("/billing/trial", %{"cf-turnstile-response" => "fixture"})

    assert %{"_clay_device" => cookie} = conn.resp_cookies
    assert cookie.http_only
    assert cookie.max_age == 90 * 86_400
    earlier = Repo.get_by!(Trial, tenant_id: first.tenant_id)
    assert {:ok, :active} = deliver(completed(context, earlier, Fixture.card()))

    second = user_fixture()

    conn =
      conn
      |> recycle()
      |> log_in_user(second)
      |> Map.put(:remote_ip, ip())
      |> post("/billing/trial", %{"cf-turnstile-response" => "fixture"})

    refute Map.has_key?(conn.resp_cookies, "_clay_device")
    trial = Repo.get_by!(Trial, tenant_id: second.tenant_id)
    assert trial.device_hash == earlier.device_hash
    refute trial.ip_hash == earlier.ip_hash
    assert {:ok, :verification_required} = deliver(completed(context, trial, Fixture.card()))

    forged = user_fixture()

    conn =
      context.conn
      |> put_req_cookie("_clay_device", cookie.value <> "x")
      |> log_in_user(forged)
      |> Map.put(:remote_ip, ip())
      |> post("/billing/trial", %{"cf-turnstile-response" => "fixture"})

    assert %{"_clay_device" => %{value: reissued}} = conn.resp_cookies
    refute reissued == cookie.value
    trial = Repo.get_by!(Trial, tenant_id: forged.tenant_id)
    refute trial.device_hash == earlier.device_hash
    assert {:ok, :active} = deliver(completed(context, trial, Fixture.card()))
  end

  test "a device counts only within its window and is stored as a keyed hash", context do
    device = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    %{trial: earlier} = start(context, ip(), device)
    assert earlier.device_hash == keyed_device(device)
    assert {:ok, :active} = deliver(completed(context, earlier, Fixture.card()))

    old = DateTime.add(DateTime.utc_now(), -91, :day)
    Repo.update_all(where(Trial, id: ^earlier.id), set: [inserted_at: old])
    %{trial: trial} = start(context, ip(), device)
    assert {:ok, :active} = deliver(completed(context, trial, Fixture.card()))

    configure(%{"device_window_days" => 120})
    %{trial: trial} = start(context, ip(), device)
    assert trial.terms["device_window_days"] == 120
    assert {:ok, :verification_required} = deliver(completed(context, trial, Fixture.card()))
  end

  test "IP and device hashes are forgotten once they no longer count", context do
    device = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    %{trial: decided} = activate_with(context, device)
    %{trial: recent} = activate_with(context, device <> "r")
    %{trial: waiting} = start(context, ip(), device <> "w")
    %{scope: scope, trial: abandoned} = start(context, ip(), device <> "a")
    %{trial: device_only} = activate_with(context, device <> "d")

    ago = &DateTime.add(DateTime.utc_now(), -&1, :day)
    Repo.update_all(where(Trial, id: ^decided.id), set: [inserted_at: ago.(91)])
    Repo.update_all(where(Trial, id: ^waiting.id), set: [inserted_at: ago.(91)])

    Repo.update_all(where(Trial, id: ^abandoned.id),
      set: [inserted_at: ago.(91), updated_at: ago.(91)]
    )

    Repo.update_all(where(Trial, id: ^device_only.id), set: [inserted_at: ago.(31)])

    assert :ok = perform_job(TrialSignals, %{})

    assert %Trial{ip_hash: nil, device_hash: nil} = Repo.get!(Trial, decided.id)
    assert %Trial{ip_hash: "" <> _, device_hash: "" <> _} = Repo.get!(Trial, recent.id)
    assert %Trial{ip_hash: "" <> _, device_hash: "" <> _} = Repo.get!(Trial, waiting.id)
    assert %Trial{ip_hash: nil, device_hash: nil} = Repo.get!(Trial, abandoned.id)
    assert %Trial{ip_hash: nil, device_hash: "" <> _} = Repo.get!(Trial, device_only.id)

    assert {:ok, _} = Trials.start(scope, ip(), device <> "a")
    resumed = Repo.get!(Trial, abandoned.id)
    assert resumed.device_hash == keyed_device(device <> "a")
    assert "" <> _ = resumed.ip_hash
    assert :ok = perform_job(TrialSignals, %{})
    assert %Trial{device_hash: "" <> _} = Repo.get!(Trial, abandoned.id)
  end

  test "IPv6 addresses in one /64 count as one network", context do
    %{trial: earlier} = start(context, {0x2001, 0xDB8, 7, 1, 0, 0, 0, 1})
    assert {:ok, :active} = deliver(completed(context, earlier, Fixture.card()))
    %{trial: trial} = start(context, {0x2001, 0xDB8, 7, 1, 0xAB, 0xCD, 0, 9})
    assert {:ok, :verification_required} = deliver(completed(context, trial, Fixture.card()))
  end

  test "a trial live this month counts against the ceiling even if it started last month",
       context do
    %{scope: scope} = activate(context)
    now = DateTime.utc_now()
    month = %{DateTime.truncate(now, :second) | day: 1, hour: 0, minute: 0, second: 0}
    started = DateTime.add(month, -2, :day)

    Repo.update_all(where(Trial, tenant_id: ^scope.tenant_id), set: [starts_at: started])
    assert Decimal.equal?(Trials.committed_usd(), 5)

    Repo.update_all(where(Trial, tenant_id: ^scope.tenant_id),
      set: [ends_at: DateTime.add(month, -1, :second)]
    )

    assert Decimal.equal?(Trials.committed_usd(), 0)
  end

  test "an account that buys during its trial gets no trial reminder", context do
    %{scope: scope, trial: trial} = activate(context)
    now = DateTime.utc_now()

    {:ok, _} =
      Usage.configure_account(scope.tenant_id, :credits, now, DateTime.add(now, 30, :day))

    flush_emails()

    assert {:cancel, :trial_not_active} =
             perform_job(TrialMail, %{trial_id: trial.id, kind: "reminder"})

    assert_no_email_sent()
    assert %{paid?: true} = Trials.status(scope)
  end

  test "the monthly ceiling waitlists trials and starts them in order when room opens",
       context do
    configure(%{"monthly_ceiling_usd" => "11"})
    first = activate(context)
    activate(context)
    assert Decimal.equal?(Trials.committed_usd(), 10)

    third = start(context)
    fourth = start(context)
    assert {:ok, :waitlisted} = deliver(completed(context, third.trial, Fixture.card()))
    assert {:ok, :waitlisted} = deliver(completed(context, fourth.trial, Fixture.card()))
    assert Repo.get(Account, third.scope.tenant_id) == nil
    assert %{full?: true, position: 1} = Trials.status(third.scope)
    assert %{position: 2} = Trials.status(fourth.scope)
    assert %{eligible?: true, full?: true} = Trials.status(Scope.for_user(user_fixture()))

    assert :ok = perform_job(TrialWaitlist, %{})
    assert Repo.get!(Trial, third.trial.id).state == :waitlisted

    # An ended trial counts only what it used, here $1 of its $5.
    ended = DateTime.add(DateTime.utc_now(), -1, :second)

    Repo.update_all(
      from(g in Usage.Grant, where: g.tenant_id == ^first.scope.tenant_id),
      set: [
        remaining: Decimal.new(100),
        starts_at: DateTime.add(ended, -1, :day),
        expires_at: ended
      ]
    )

    assert Decimal.equal?(Trials.committed_usd(), 6)
    assert :ok = perform_job(TrialWaitlist, %{})
    assert Repo.get!(Trial, third.trial.id).state == :active
    assert Repo.get!(Trial, fourth.trial.id).state == :waitlisted
    assert_enqueued(worker: TrialMail, args: %{trial_id: third.trial.id, kind: "started"})
    assert Decimal.equal?(Usage.balance(third.scope.tenant_id), 125)

    flush_emails()
    assert :ok = perform_job(TrialMail, %{trial_id: third.trial.id, kind: "started"})
    assert_email_sent(subject: "Your Clay trial has started")
  end

  test "a waitlisted account that buys a pack leaves the queue", context do
    configure(%{"monthly_ceiling_usd" => "5"})
    activate(context)
    %{scope: scope, trial: trial} = start(context)
    assert {:ok, :waitlisted} = deliver(completed(context, trial, Fixture.card()))
    now = DateTime.utc_now()

    {:ok, _} =
      Usage.configure_account(scope.tenant_id, :credits, now, DateTime.add(now, 30, :day))

    configure(%{"monthly_ceiling_usd" => "150"})

    assert :ok = perform_job(TrialWaitlist, %{})
    assert %Trial{state: :refused, reason: "paid_account"} = Repo.get!(Trial, trial.id)
    assert Repo.get!(Account, scope.tenant_id).plan == :credits
  end

  test "cap, duration and reminder come from configuration and are kept per trial",
       context do
    configure(%{"cap_usd" => "2.5", "days" => 7, "reminder_day" => 5})
    %{scope: scope, trial: trial} = start(context)
    configure(%{"cap_usd" => "9", "days" => 30})
    assert {:ok, :active} = deliver(completed(context, trial, Fixture.card()))

    trial = Repo.get!(Trial, trial.id)
    assert DateTime.diff(trial.ends_at, trial.starts_at, :day) == 7
    assert Decimal.equal?(Usage.balance(scope.tenant_id), Decimal.new("62.5"))

    assert_enqueued(
      worker: TrialMail,
      args: %{trial_id: trial.id, kind: "reminder"},
      scheduled_at: DateTime.add(trial.starts_at, 5, :day)
    )
  end

  test "paid accounts, missing human checks and forged events start nothing", context do
    user = user_fixture()
    scope = Scope.for_user(user)
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(scope.tenant_id, :pro, now, DateTime.add(now, 30, :day))
    assert {:error, :not_eligible} = Trials.start(scope, ip())
    refute Trials.status(scope).eligible?

    paid =
      context.conn
      |> log_in_user(scope.user)
      |> put_req_header("accept", "text/html")
      |> Map.put(:remote_ip, ip())
      |> post("/billing/trial", %{"cf-turnstile-response" => "fixture"})

    assert Phoenix.Flash.get(paid.assigns.flash, :error) =~ "already has a pack or Pro"

    other = user_fixture()

    conn =
      context.conn
      |> log_in_user(other)
      |> put_req_header("accept", "text/html")
      |> Map.put(:remote_ip, ip())
      |> post("/billing/trial", %{})

    assert redirected_to(conn) == "/usage"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "card check is unavailable"
    assert Repo.get_by(Trial, tenant_id: other.tenant_id) == nil
    assert Agent.get(context.state, & &1.requests) == []

    victim = start(context)
    attacker = start(context)
    attacker_customer = Repo.get!(Customer, attacker.scope.tenant_id)

    forged =
      Fixture.event(
        "checkout.session.completed",
        Fixture.trial_session(victim.trial, attacker_customer, %{
          "mode" => "setup",
          "setup_intent" => "seti_forged"
        })
      )

    assert {:error, :trial_not_found} = deliver(forged)
    assert Repo.get!(Trial, victim.trial.id).state == :pending

    expired =
      Fixture.event(
        "checkout.session.expired",
        Fixture.trial_session(victim.trial, Repo.get!(Customer, victim.scope.tenant_id), %{})
      )

    assert {:ok, :ignored} = deliver(expired)
  end

  defp start(context, ip \\ ip(), device \\ nil) do
    scope = Scope.for_user(user_fixture())
    assert {:ok, %{id: _}} = Trials.start(scope, ip, device)
    %{scope: scope, trial: Repo.get_by!(Trial, tenant_id: scope.tenant_id), context: context}
  end

  defp activate(context) do
    started = start(context)
    assert {:ok, :active} = deliver(completed(context, started.trial, Fixture.card()))
    started
  end

  defp activate_with(context, device) do
    started = start(context, ip(), device)
    assert {:ok, :active} = deliver(completed(context, started.trial, Fixture.card()))
    started
  end

  defp completed(context, trial, card) do
    customer = Repo.get!(Customer, trial.tenant_id)
    intent = Fixture.setup_intent(trial.id, customer.stripe_id, card)
    Agent.update(context.state, &put_in(&1, [:intents, intent["id"]], intent))

    Fixture.event(
      "checkout.session.completed",
      Fixture.trial_session(trial, customer, %{
        "mode" => "setup",
        "setup_intent" => intent["id"],
        "payment_status" => "no_payment_required"
      })
    )
  end

  defp paid(context, trial, card, outcome) do
    customer = Repo.get!(Customer, trial.tenant_id)
    intent = Fixture.payment_intent(trial.id, card, outcome)
    Agent.update(context.state, &put_in(&1, [:intents, intent["id"]], intent))

    Fixture.event(
      "checkout.session.completed",
      Fixture.trial_session(trial, customer, %{
        "mode" => "payment",
        "payment_intent" => intent["id"],
        "payment_status" => "paid"
      })
    )
  end

  defp keyed_device(device) do
    secret = Application.fetch_env!(:clay, ClayWeb.Endpoint)[:secret_key_base]
    key = Plug.Crypto.KeyGenerator.generate(secret, "clay billing trial markers")
    :crypto.mac(:hmac, :sha256, key, "device:" <> device) |> Base.encode16(case: :lower)
  end

  defp configure(changes) do
    Application.put_env(
      :clay,
      :billing_trial,
      Map.merge(Application.fetch_env!(:clay, :billing_trial), changes)
    )
  end

  defp deliver(event) do
    body = Jason.encode!(event)
    Billing.receive_webhook(body, Fixture.sign(body))
  end

  defp webhook(conn, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("stripe-signature", Fixture.sign(body))
    |> post("/webhooks/stripe", body)
  end

  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  defp ip do
    n = System.unique_integer([:positive])
    {10, rem(div(n, 65_536), 256), rem(div(n, 256), 256), rem(n, 256)}
  end

  defp verification_required(context) do
    started = start(context)
    no_cvc = Fixture.card(%{"checks" => %{"cvc_check" => "unavailable"}})
    assert {:ok, :verification_required} = deliver(completed(context, started.trial, no_cvc))
    assert {:ok, _} = Trials.start(started.scope, ip())
    %{started | trial: Repo.get!(Trial, started.trial.id)}
  end

  defp refunds(context) do
    context.state
    |> Agent.get(& &1.requests)
    |> Enum.filter(&match?({"POST", "/v1/refunds", _, _}, &1))
    |> Enum.map(fn {_, _, _, form} -> form["payment_intent"] end)
  end

  test "malformed and absent setup intents refuse with invalid_setup_intent", context do
    started = start(context)
    event = completed(context, started.trial, Fixture.card())
    id = event["data"]["object"]["setup_intent"]
    Agent.update(context.state, &put_in(&1, [:intents, id], %{"livemode" => false}))
    assert {:error, :invalid_setup_intent} = deliver(event)

    assert {:error, :invalid_setup_intent} =
             deliver(put_in(event, ["data", "object", "setup_intent"], nil))

    assert Repo.get!(Trial, started.trial.id).state == :pending
  end

  test "malformed and absent payment intents refuse with invalid_payment_intent", context do
    started = verification_required(context)

    event =
      paid(context, started.trial, Fixture.card(), %{"risk_level" => "normal", "risk_score" => 1})

    id = event["data"]["object"]["payment_intent"]
    Agent.update(context.state, &put_in(&1, [:intents, id], %{"livemode" => false}))
    assert {:error, :invalid_payment_intent} = deliver(event)

    assert {:error, :invalid_payment_intent} =
             deliver(put_in(event, ["data", "object", "payment_intent"], nil))

    assert Repo.get!(Trial, started.trial.id).state == :verification_required
  end

  test "a malformed successful refund cannot activate a trial", context do
    started = verification_required(context)

    event =
      paid(context, started.trial, Fixture.card(), %{"risk_level" => "normal", "risk_score" => 1})

    Application.put_env(
      :clay,
      :stripe,
      Keyword.put(Stripe.config(), :plug, fn conn ->
        if conn.request_path == "/v1/refunds",
          do: Req.Test.json(conn, %{"livemode" => false}),
          else: Fixture.call(conn, context.state)
      end)
    )

    assert {:error, :invalid_refund} = deliver(event)
    assert Repo.get!(Trial, started.trial.id).state == :verification_required
  end
end
