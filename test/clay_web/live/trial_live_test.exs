defmodule ClayWeb.TrialLiveTest do
  # shared: application config billing_trial, Clay.Turnstile is global
  use ClayWeb.ConnCase, async: false
  @moduletag area: :ui
  import Phoenix.LiveViewTest
  alias Clay.{Repo, Usage}
  alias Clay.Billing.{Trial, Trials}

  setup :register_and_log_in_user

  # A free account row makes the tenant metered, as every hosted tenant is.
  setup %{scope: scope} do
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(scope.tenant_id, :free, now, DateTime.shift(now, month: 1))
    :ok
  end

  setup do
    turnstile = Application.get_env(:clay, Clay.Turnstile)

    Application.put_env(:clay, Clay.Turnstile,
      site_key: "fixture",
      secret_key: "fixture",
      hostname: "fixture.local"
    )

    on_exit(fn ->
      if turnstile,
        do: Application.put_env(:clay, Clay.Turnstile, turnstile),
        else: Application.delete_env(:clay, Clay.Turnstile)
    end)
  end

  test "a free account sees the offer and a human-checked form that posts to the trial route",
       %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/usage")
    assert html =~ "Try Clay free for 14 days"
    assert html =~ "$5 of design time for one project"
    assert has_element?(view, "#trial-start", "Start free trial")
    refute has_element?(view, "#trial-form")

    view |> element("#trial-start") |> render_click()
    assert has_element?(view, "#trial-form[action='/billing/trial'][method='post']")
    assert has_element?(view, "#trial-human-check[data-action='trial']")
    assert has_element?(view, "#trial-submit", "Continue to card check")
  end

  test "a full month offers the waitlist", %{conn: conn, scope: scope} do
    original = Application.fetch_env!(:clay, :billing_trial)
    on_exit(fn -> Application.put_env(:clay, :billing_trial, original) end)

    Application.put_env(
      :clay,
      :billing_trial,
      Map.put(original, "monthly_ceiling_usd", "4")
    )

    assert Trials.status(scope).full?
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-full", "This month's trials are full")
    assert has_element?(view, "#trial-start", "Join the waitlist")
  end

  test "each trial state shows its own next step", %{conn: conn, scope: scope} do
    trial = insert_trial(scope, :pending)
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-pending", "Finish your card check")
    refute has_element?(view, "#trial-start")

    update(trial, state: :verification_required)
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-verify", "We need a $1 charge")
    assert has_element?(view, "#trial-verify", "Stripe refunds it")
    view |> element("#trial-confirm") |> render_click()
    assert has_element?(view, "#trial-submit", "Continue to payment")

    update(trial, state: :waitlisted, waitlisted_at: DateTime.utc_now())
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-waitlisted", "You're number 1 on the waitlist")

    update(trial, state: :refused, reason: "prepaid_card")
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-refused", "not a prepaid card")

    now = DateTime.utc_now()
    ends = DateTime.add(now, 14, :day)
    {:ok, _} = Usage.configure_account(scope.tenant_id, :trial, now, ends)
    update(trial, state: :active, reason: nil, starts_at: now, ends_at: ends)
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-active", "14 days left")

    update(trial, ends_at: DateTime.add(now, 30, :minute))
    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-active", "1 day left")
    assert has_element?(view, "#trial-active", "Nothing is charged when it ends")

    update(trial,
      starts_at: DateTime.add(now, -15, :day),
      ends_at: DateTime.add(now, -1, :day)
    )

    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-ended", "Your free trial has ended")
  end

  test "paid accounts don't see the trial", %{conn: conn, scope: scope} do
    now = DateTime.utc_now()
    {:ok, _} = Usage.configure_account(scope.tenant_id, :pro, now, DateTime.add(now, 30, :day))
    {:ok, view, _} = live(conn, ~p"/usage")
    refute has_element?(view, "#usage-trial")
  end

  test "an account that paid after a trial sees no trial block", %{conn: conn, scope: scope} do
    now = DateTime.utc_now()
    trial = insert_trial(scope, :pending)

    update(trial,
      state: :active,
      starts_at: DateTime.add(now, -15, :day),
      ends_at: DateTime.add(now, -1, :day)
    )

    {:ok, view, _} = live(conn, ~p"/usage")
    assert has_element?(view, "#trial-ended")

    {:ok, _} =
      Usage.configure_account(scope.tenant_id, :credits, now, DateTime.add(now, 30, :day))

    for state <- [:active, :waitlisted, :verification_required] do
      update(trial, state: state, ends_at: DateTime.add(now, 5, :day), waitlisted_at: now)
      {:ok, view, _} = live(conn, ~p"/usage")
      refute has_element?(view, "#usage-trial")
    end
  end

  # Render each persisted trial state without Trials.start/3 opening Stripe Checkout.
  defp insert_trial(scope, state) do
    Repo.insert!(%Trial{
      tenant_id: scope.tenant_id,
      state: state,
      terms: Trials.terms()
    })
  end

  defp update(trial, attrs),
    do: Repo.get!(Trial, trial.id) |> Ecto.Changeset.change(attrs) |> Repo.update!()
end
