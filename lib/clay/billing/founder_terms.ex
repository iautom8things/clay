defmodule Clay.Billing.FounderTerms do
  @moduledoc false
  import Ecto.Query
  alias Ecto.Changeset
  alias Clay.Repo

  alias Clay.Billing.{
    Checkout,
    Customer,
    Events,
    Founder,
    Grants,
    Invoice,
    RenewalJob,
    Stripe,
    Subscription
  }

  def invoice(checkout, sub, id, start, finish) do
    case Repo.get(Invoice, id) do
      %Invoice{} = invoice ->
        if invoice.subscription_id != sub.id or invoice.period_start != start or
             invoice.period_end != finish,
           do: Repo.rollback(:idempotency_conflict)

        ensure_renewal(sub, invoice)
        invoice

      nil ->
        founder = Repo.get_by(Founder, checkout_id: checkout.id)

        first? =
          founder != nil and
            not Repo.exists?(from i in Invoice, where: i.subscription_id == ^sub.id)

        verified_anchor =
          if founder && not first?, do: founder.starts_at, else: sub.billing_anchor

        Grants.periods(checkout.offer["months"], start, finish, verified_anchor)
        begins = if first?, do: founder.starts_at, else: start

        ends =
          if first?, do: DateTime.shift(begins, month: checkout.offer["months"]), else: finish

        anchor = if founder, do: founder.starts_at, else: sub.billing_anchor

        invoice =
          Repo.insert!(%Invoice{
            id: id,
            tenant_id: checkout.tenant_id,
            subscription_id: sub.id,
            period_start: start,
            period_end: finish,
            service_start: begins,
            service_end: ends,
            anchor: anchor,
            founder_first: first?
          })

        ensure_renewal(sub, invoice)
        invoice
    end
  end

  def reschedule(founder) do
    checkout = founder.checkout_id && Repo.get(Checkout, founder.checkout_id)

    if checkout && checkout.offer["mode"] == "subscription" do
      for invoice <-
            Repo.all(
              from i in Invoice,
                join: s in Subscription,
                on: s.id == i.subscription_id,
                where: s.checkout_id == ^checkout.id and i.founder_first
            ) do
        sub = Repo.get!(Subscription, invoice.subscription_id)
        ends = DateTime.shift(founder.starts_at, month: checkout.offer["months"])

        invoice =
          invoice
          |> Changeset.change(
            service_start: founder.starts_at,
            service_end: ends,
            anchor: founder.starts_at
          )
          |> Repo.update!()

        Grants.reschedule(checkout, invoice)

        if sub.status in ["active", "trialing", "past_due"] do
          %{"subscription_id" => sub.id} |> RenewalJob.new() |> Oban.insert!()
        end
      end
    end
  end

  def reconcile(sub) do
    if sub.status in ["active", "trialing", "past_due"] do
      now = DateTime.utc_now()

      invoice =
        Repo.one(
          from i in Invoice,
            where: i.subscription_id == ^sub.id and i.service_end > ^now,
            order_by: i.service_start,
            limit: 1
        )

      if invoice do
        ensure_renewal(sub, invoice)
        Grants.subscription(Repo.get!(Checkout, sub.checkout_id), invoice, true)
      end
    end
  end

  def sync_renewal(subscription_id) do
    sub = Repo.get!(Subscription, subscription_id)
    customer = Repo.get!(Customer, sub.tenant_id)

    with {:ok, current} <- Stripe.request(:get, "/subscriptions/" <> sub.id),
         {:ok, pending} <- prepare_renewal(sub, customer, current) do
      case pending do
        nil ->
          {:ok, :ignored}

        {sub, invoice} ->
          with {:ok, ends} <- request_renewal(sub, invoice.service_end, customer.stripe_id),
               {:ok, result} <- confirm_renewal(sub, invoice, ends) do
            if result == :changed, do: {:error, :renewal_changed}, else: {:ok, :synced}
          end
      end
    end
  end

  defp prepare_renewal(sub, customer, current) do
    Repo.transact(fn ->
      Repo.one!(from c in Customer, where: c.tenant_id == ^customer.tenant_id, lock: "FOR UPDATE")
      local = Repo.get!(Subscription, sub.id)

      cond do
        local.revision != sub.revision ->
          {:error, :subscription_changed}

        local.status in ["canceled", "incomplete_expired"] ->
          {:ok, nil}

        true ->
          with {:ok, sub} <-
                 Events.mirror_current(
                   customer.stripe_id,
                   sub.id,
                   current,
                   System.system_time(:second)
                 ) do
            invoice = Repo.get_by(Invoice, subscription_id: sub.id, founder_first: true)
            pending = if invoice && renewal_needed?(sub, invoice), do: {sub, invoice}
            {:ok, pending}
          end
      end
    end)
  end

  defp confirm_renewal(sub, invoice, ends) do
    Repo.transact(fn ->
      Repo.one!(from c in Customer, where: c.tenant_id == ^sub.tenant_id, lock: "FOR UPDATE")

      Repo.get!(Subscription, sub.id)
      |> Subscription.changeset(%{renewal_at: ends})
      |> Repo.update!(force: true)

      current = Repo.get!(Invoice, invoice.id)
      {:ok, if(current.service_end == ends, do: :synced, else: :changed)}
    end)
  end

  defp ensure_renewal(sub, invoice) do
    if renewal_needed?(sub, invoice), do: align_renewal(sub, invoice.service_end)
  end

  defp renewal_needed?(sub, invoice) do
    invoice.founder_first and sub.status in ["active", "trialing", "past_due"] and
      DateTime.compare(invoice.service_end, DateTime.utc_now()) == :gt and
      sub.renewal_at != invoice.service_end
  end

  defp align_renewal(sub, ends) do
    customer = Repo.get!(Customer, sub.tenant_id)

    case request_renewal(sub, ends, customer.stripe_id) do
      {:ok, _} -> sub |> Subscription.changeset(%{renewal_at: ends}) |> Repo.update!(force: true)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp request_renewal(sub, ends, customer_id) do
    renewal = DateTime.to_unix(ends)

    with {:ok,
          %{"id" => id, "customer" => customer, "livemode" => false, "trial_end" => ^renewal}} <-
           Stripe.request(
             :post,
             "/subscriptions/" <> sub.id,
             [{"trial_end", Integer.to_string(renewal)}, {"proration_behavior", "none"}],
             "founder-renewal:#{sub.id}:#{renewal}"
           ),
         true <- id == sub.id and customer == customer_id do
      {:ok, ends}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_stripe_response}
    end
  end
end
