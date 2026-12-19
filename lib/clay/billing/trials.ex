defmodule Clay.Billing.Trials do
  @moduledoc """
  Card-on-file trials. Stripe Checkout saves a card without charging it. A
  verified card starts a capped trial for one project, or joins the waitlist
  when the monthly ceiling is full. High-risk signals ask for a $1 charge,
  whose Radar score can refuse the trial.
  """
  import Ecto.Query
  require Logger
  alias Ecto.Changeset
  alias Clay.{Accounts.User, Authz, Billing, Repo, Usage}
  alias Clay.Billing.{Catalog, Customer, Grants, Stripe, Trial, TrialMail, TrialMarker}
  alias Clay.Usage.Account

  @doc "Current trial terms, with the dollar cap converted to credits."
  def terms do
    config = Application.fetch_env!(:clay, :billing_trial)

    credits =
      config["cap_usd"]
      |> Decimal.new()
      |> Decimal.div(Decimal.new(Catalog.units()["cost_usd"]))
      |> Decimal.round(9)
      |> Decimal.normalize()

    Map.put(config, "credits", Decimal.to_string(credits, :normal))
  end

  @doc "What the usage page shows about this tenant's trial."
  def status(scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})
    trial = Repo.get_by(Trial, tenant_id: scope.tenant_id)
    plan = plan(scope.tenant_id)

    %{
      trial: trial,
      terms: (trial && trial.terms) || terms(),
      eligible?: is_nil(trial) and plan == :free,
      paid?: plan in [:credits, :pro],
      full?: full?(),
      position: trial && trial.state == :waitlisted && position(trial)
    }
  end

  @doc """
  Starts or resumes the card check and returns a Checkout URL. A pending trial
  gets a new card-saving session; a high-risk trial gets the $1 session. The IP
  and device ID are kept only as keyed hashes, as risk signals.
  """
  def start(scope, ip, device \\ nil) do
    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}) do
      Repo.transact(fn ->
        user = Repo.one!(from u in User, where: u.id == ^scope.user.id, lock: "FOR UPDATE")

        case Repo.get_by(Trial, tenant_id: user.tenant_id) do
          %Trial{state: state} = trial when state in [:pending, :verification_required] ->
            if free_account?(user.tenant_id),
              do: session(user, resume(trial, ip, device), kind(state)),
              else: {:error, :not_eligible}

          %Trial{} ->
            {:error, :trial_used}

          nil ->
            new_trial(user, ip, device)
        end
      end)
    end
  end

  defp new_trial(user, ip, device) do
    if free_account?(user.tenant_id) do
      trial =
        Repo.insert!(%Trial{
          tenant_id: user.tenant_id,
          ip_hash: ip_hash(ip),
          device_hash: device_hash(device),
          terms: terms()
        })

      if mark(trial, "email:" <> normalize_email(user.email)),
        do: session(user, trial, :setup),
        else: {:error, :trial_used}
    else
      {:error, :not_eligible}
    end
  end

  # A resumed trial carries the signals of this request, so one abandoned long
  # ago neither keeps old hashes nor loses its risk check.
  defp resume(trial, ip, device) do
    trial
    |> Changeset.change(ip_hash: ip_hash(ip), device_hash: device_hash(device))
    |> Changeset.force_change(:updated_at, DateTime.utc_now())
    |> Repo.update!()
  end

  defp kind(:pending), do: :setup
  defp kind(:verification_required), do: :verification

  defp session(user, trial, kind) do
    with {:ok, customer} <- Billing.customer(user),
         {:ok, %{"id" => id, "url" => url, "livemode" => false}} when is_binary(url) <-
           Stripe.request(
             :post,
             "/checkout/sessions",
             session_form(kind, customer, trial),
             "trial:#{trial.id}:" <> Ecto.UUID.generate()
           ) do
      trial |> Changeset.change(stripe_session_id: id) |> Repo.update!()
      {:ok, %{id: id, url: url}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_stripe_response}
    end
  end

  defp session_form(kind, customer, trial) do
    return_url = Stripe.config()[:return_url] |> URI.parse() |> URI.append_query("trial=1")
    expires = DateTime.utc_now() |> DateTime.add(1, :hour) |> DateTime.to_unix()

    common = [
      {"customer", customer.stripe_id},
      {"payment_method_types[0]", "card"},
      {"success_url", URI.to_string(return_url)},
      {"cancel_url", URI.to_string(return_url)},
      {"expires_at", Integer.to_string(expires)},
      {"metadata[trial_id]", trial.id},
      {"client_reference_id", trial.id}
    ]

    case kind do
      :setup ->
        [{"mode", "setup"}, {"setup_intent_data[metadata][trial_id]", trial.id} | common]

      :verification ->
        [
          {"mode", "payment"},
          {"line_items[0][price]", trial.terms["verification"]["price_id"]},
          {"line_items[0][quantity]", "1"},
          {"automatic_tax[enabled]", "true"},
          {"customer_update[address]", "auto"},
          {"billing_address_collection", "required"},
          {"payment_intent_data[metadata][trial_id]", trial.id}
          | common
        ]
    end
  end

  @doc """
  Applies a completed trial Checkout inside the webhook transaction. The card is
  read from Stripe, never from the event body.
  """
  def checkout_completed(%{"metadata" => %{"trial_id" => id}} = session) do
    with {:ok, trial} <- lock_trial(id, session["customer"]) do
      case {session["mode"], session["status"], session["payment_status"], trial.state} do
        {"setup", "complete", _, :pending} ->
          card_saved(trial, session["setup_intent"])

        {"payment", "complete", "paid", _} ->
          verification_paid(trial, session["payment_intent"])

        _ ->
          {:ok, :ignored}
      end
    end
  end

  defp card_saved(trial, setup_intent) when is_binary(setup_intent) do
    case Stripe.request(:get, "/setup_intents/#{setup_intent}?expand%5B%5D=payment_method") do
      {:ok,
       %{
         "status" => "succeeded",
         "livemode" => false,
         "metadata" => %{"trial_id" => id},
         "payment_method" => %{"card" => %{} = card}
       }}
      when id == trial.id ->
        high_risk? =
          get_in(card, ["checks", "cvc_check"]) != "pass" or shared_network?(trial) or
            shared_device?(trial)

        screen(trial, card, if(high_risk?, do: :check, else: :none))

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_setup_intent}
    end
  end

  defp card_saved(_, _), do: {:error, :invalid_setup_intent}

  # Every paid $1 session is refunded, even one paid after the trial moved on
  # (a second tab, or a retry before the first webhook landed). Only a trial
  # still waiting for the check is decided by it.
  defp verification_paid(trial, payment_intent) when is_binary(payment_intent) do
    case Stripe.request(:get, "/payment_intents/#{payment_intent}?expand%5B%5D=latest_charge") do
      {:ok,
       %{
         "status" => "succeeded",
         "livemode" => false,
         "metadata" => %{"trial_id" => id},
         "latest_charge" => %{} = charge
       }}
      when id == trial.id ->
        with :ok <- refund(trial, payment_intent, charge) do
          if trial.state == :verification_required,
            do: decide(trial, charge),
            else: {:ok, :refunded}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_payment_intent}
    end
  end

  defp verification_paid(_, _), do: {:error, :invalid_payment_intent}

  defp decide(trial, %{"outcome" => %{} = outcome} = charge) do
    score = outcome["risk_score"]
    trial = trial |> Changeset.change(risk_score: score) |> Repo.update!()

    risky? =
      outcome["risk_level"] == "highest" or
        (is_integer(score) and score >= trial.terms["radar_block_score"])

    card = get_in(charge, ["payment_method_details", "card"]) || %{}
    screen(trial, card, if(risky?, do: :refuse, else: :none))
  end

  defp decide(trial, _charge) do
    Logger.error(%{event: :trial_charge_without_outcome, tenant_id: trial.tenant_id})

    refuse(trial, "card_unverified")
  end

  # The charge is read fresh from Stripe, so a retry after a refund that
  # succeeded skips it, whether or not the idempotency key has expired.
  defp refund(_trial, _payment_intent, %{"refunded" => true}), do: :ok

  defp refund(trial, payment_intent, _charge) do
    case Stripe.request(
           :post,
           "/refunds",
           [{"payment_intent", payment_intent}, {"metadata[trial_id]", trial.id}],
           "trial-refund:" <> payment_intent
         ) do
      {:ok, %{"livemode" => false, "status" => status}} when status in ~w(succeeded pending) ->
        :ok

      other ->
        Logger.error(%{event: :trial_refund_failed, tenant_id: trial.tenant_id})

        if match?({:error, _}, other), do: other, else: {:error, :invalid_refund}
    end
  end

  # Both the saved card and the card that paid $1 are marked, so neither can
  # start another trial.
  defp screen(trial, card, risk) do
    fingerprint = card["fingerprint"]

    cond do
      not is_binary(fingerprint) -> refuse(trial, "card_unverified")
      not mark(trial, "card:" <> fingerprint) -> refuse(trial, "card_used")
      card["funding"] == "prepaid" -> refuse(trial, "prepaid_card")
      risk == :refuse -> refuse(trial, "risk")
      risk == :check -> {:ok, hold(trial, :verification_required).state}
      true -> trial |> hold(:waitlisted) |> admit()
    end
  end

  defp hold(trial, :waitlisted),
    do:
      Repo.update!(Changeset.change(trial, state: :waitlisted, waitlisted_at: DateTime.utc_now()))

  defp hold(trial, state), do: Repo.update!(Changeset.change(trial, state: state))

  defp admit(trial) do
    promote(except: trial.id)
    {:ok, Repo.get!(Trial, trial.id).state}
  end

  defp refuse(trial, reason) do
    trial
    |> Changeset.change(state: :refused, reason: reason)
    |> Repo.update!()

    {:ok, :refused}
  end

  @doc """
  Starts waitlisted trials in arrival order while the monthly ceiling has room.
  Starts are emailed, except `:except`, whose owner is watching the page.
  """
  def promote(opts \\ []) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('billing_trials', 0))")

    Trial
    |> where(state: :waitlisted)
    |> order_by([:waitlisted_at, :id])
    |> lock("FOR UPDATE")
    |> Repo.all()
    |> Enum.reduce_while([], fn trial, started ->
      cond do
        not free_account?(trial.tenant_id) ->
          refuse(trial, "paid_account")
          {:cont, started}

        room?(trial.terms["credits"]) ->
          activate(trial, trial.id != opts[:except])
          {:cont, [trial.id | started]}

        true ->
          {:halt, started}
      end
    end)
    |> Enum.reverse()
  end

  defp activate(trial, notify?) do
    now = DateTime.utc_now()
    ends = DateTime.add(now, trial.terms["days"], :day)

    case Usage.configure_account(trial.tenant_id, :trial, now, ends) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    Grants.trial(trial.tenant_id, "trial:" <> trial.id, trial.terms["credits"], now, ends)

    trial
    |> Changeset.change(state: :active, starts_at: now, ends_at: ends)
    |> Repo.update!()

    reminder = DateTime.add(now, trial.terms["reminder_day"], :day)
    Oban.insert!(TrialMail.new(%{trial_id: trial.id, kind: "reminder"}, scheduled_at: reminder))
    if notify?, do: Oban.insert!(TrialMail.new(%{trial_id: trial.id, kind: "started"}))
  end

  @doc """
  Worst-case trial cost this UTC month: every trial live at some point this
  month, at its cap while live and at its use once ended.
  """
  def committed_usd(now \\ DateTime.utc_now()) do
    month = %{DateTime.truncate(now, :second) | day: 1, hour: 0, minute: 0, second: 0}

    %{rows: [[credits]]} =
      Repo.query!(
        """
        SELECT COALESCE(sum(CASE WHEN g.expires_at > $2 THEN g.credits
                                 ELSE g.credits - g.remaining END), 0)
        FROM public.billing_trials t
        JOIN public.usage_grants g
          ON g.tenant_id = t.tenant_id AND g.reference = 'trial:' || t.id::text
        WHERE t.state = 'active' AND t.ends_at > $1
        """,
        [month, now]
      )

    Catalog.cost(credits)
  end

  defp room?(credits) do
    ceiling = Decimal.new(terms()["monthly_ceiling_usd"])
    Decimal.compare(Decimal.add(committed_usd(), Catalog.cost(credits)), ceiling) != :gt
  end

  defp full?,
    do: Repo.exists?(where(Trial, state: :waitlisted)) or not room?(terms()["credits"])

  defp position(trial) do
    Repo.aggregate(
      from(t in Trial,
        where:
          t.state == :waitlisted and
            (t.waitlisted_at < ^trial.waitlisted_at or
               (t.waitlisted_at == ^trial.waitlisted_at and t.id <= ^trial.id))
      ),
      :count
    )
  end

  defp lock_trial(id, customer_id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         true <- is_binary(customer_id),
         %Customer{tenant_id: tenant} <-
           Repo.one(from c in Customer, where: c.stripe_id == ^customer_id, lock: "FOR UPDATE"),
         %Trial{tenant_id: ^tenant} = trial <-
           Repo.one(from t in Trial, where: t.id == ^id, lock: "FOR UPDATE") do
      {:ok, trial}
    else
      _ -> {:error, :trial_not_found}
    end
  end

  defp free_account?(tenant_id), do: plan(tenant_id) == :free

  defp plan(tenant_id) do
    case Repo.get(Account, tenant_id) do
      nil -> :free
      %Account{plan: plan} -> plan
    end
  end

  # True when the marker is new or already this trial's. The primary key makes a
  # concurrent claim on the same card wait for the first one to commit.
  defp mark(trial, value) do
    key = digest(value)

    Repo.insert_all(
      TrialMarker,
      [%{key: key, trial_id: trial.id, inserted_at: DateTime.utc_now()}],
      on_conflict: :nothing
    )

    Repo.one!(from m in TrialMarker, where: m.key == ^key, select: m.trial_id) == trial.id
  end

  defp shared_network?(%Trial{ip_hash: nil}), do: false

  defp shared_network?(trial) do
    since = DateTime.add(DateTime.utc_now(), -trial.terms["network_window_days"], :day)

    Repo.exists?(
      from t in Trial,
        where: t.ip_hash == ^trial.ip_hash and t.id != ^trial.id and t.inserted_at > ^since
    )
  end

  defp shared_device?(%Trial{device_hash: nil}), do: false

  defp shared_device?(trial) do
    # Trials saved before the device signal have no window in their terms.
    days = trial.terms["device_window_days"] || terms()["device_window_days"]
    since = DateTime.add(DateTime.utc_now(), -days, :day)

    Repo.exists?(
      from t in Trial,
        where:
          t.device_hash == ^trial.device_hash and t.id != ^trial.id and t.inserted_at > ^since
    )
  end

  @doc """
  Clears IP and device hashes once they are older than the current window in
  which new trials compare them, so a signal is kept only while it can match. A
  trial still waiting on Checkout counts from its last request, since resuming
  it records fresh hashes.
  """
  def forget_signals(now \\ DateTime.utc_now()) do
    terms = terms()

    forget(:ip_hash, DateTime.add(now, -terms["network_window_days"], :day)) +
      forget(:device_hash, DateTime.add(now, -terms["device_window_days"], :day))
  end

  defp forget(field, before) do
    {count, _} =
      Trial
      |> where([t], not is_nil(field(t, ^field)) and t.inserted_at <= ^before)
      |> where([t], t.state not in [:pending, :verification_required] or t.updated_at <= ^before)
      |> Repo.update_all(set: [{field, nil}])

    count
  end

  @doc """
  Normalizes an email so aliases of one inbox match: lowercase, no `+tag`, and
  for Gmail no dots and `googlemail.com` folded into `gmail.com`.
  """
  def normalize_email(email) do
    [local, domain] = email |> String.trim() |> String.downcase() |> String.split("@", parts: 2)
    [local | _] = String.split(local, "+", parts: 2)
    domain = if domain == "googlemail.com", do: "gmail.com", else: domain
    local = if domain == "gmail.com", do: String.replace(local, ".", ""), else: local
    local <> "@" <> domain
  end

  defp ip_hash(nil), do: nil

  defp ip_hash(ip), do: digest("ip:" <> to_string(:inet.ntoa(network(ip))))

  defp device_hash(nil), do: nil
  defp device_hash(device), do: digest("device:" <> device)

  # An IPv6 user can move within their /64, so only that prefix counts.
  defp network({a, b, c, d, _, _, _, _}), do: {a, b, c, d, 0, 0, 0, 0}
  defp network(ip), do: ip

  defp digest(value),
    do: :crypto.mac(:hmac, :sha256, marker_key(), value) |> Base.encode16(case: :lower)

  defp marker_key do
    secret =
      :clay |> Application.fetch_env!(ClayWeb.Endpoint) |> Keyword.fetch!(:secret_key_base)

    case :persistent_term.get(__MODULE__, nil) do
      {^secret, key} ->
        key

      _ ->
        key = Plug.Crypto.KeyGenerator.generate(secret, "clay billing trial markers")
        :persistent_term.put(__MODULE__, {secret, key})
        key
    end
  end
end
