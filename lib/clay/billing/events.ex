defmodule Clay.Billing.Events do
  @moduledoc false
  import Ecto.Query
  alias Ecto.Changeset
  alias Clay.Repo

  alias Clay.Billing.{
    Checkout,
    Customer,
    Founder,
    FounderTerms,
    Grants,
    Stripe,
    Subscription,
    Trials
  }

  def apply(%{
        "type" => type,
        "data" => %{"object" => %{"metadata" => %{"trial_id" => _}} = object}
      })
      when type in ["checkout.session.completed", "checkout.session.async_payment_succeeded"],
      do: Trials.checkout_completed(object)

  def apply(%{
        "type" => "checkout.session.expired",
        "data" => %{"object" => %{"metadata" => %{"trial_id" => _}}}
      }),
      do: {:ok, :ignored}

  def apply(%{"type" => type, "data" => %{"object" => object}} = event) do
    case type do
      type
      when type in ["checkout.session.completed", "checkout.session.async_payment_succeeded"] ->
        paid_checkout(object, event)

      "checkout.session.expired" ->
        expire_checkout(object)

      type
      when type in [
             "customer.subscription.created",
             "customer.subscription.updated",
             "customer.subscription.deleted"
           ] ->
        mirror_subscription(object, event)

      "invoice.paid" ->
        paid_invoice(object, event)

      _ ->
        {:ok, :ignored}
    end
  end

  defp paid_checkout(%{"payment_status" => "paid"} = object, event) do
    with {:ok, checkout} <- checkout_for(object["metadata"], object["customer"]),
         true <-
           checkout.stripe_id == object["id"] and checkout.offer["mode"] == object["mode"] and
             checkout.state in ["pending", "paid"] do
      checkout |> Changeset.change(state: "paid") |> Repo.update!()
      mark_founder_paid(checkout)

      if checkout.offer["mode"] == "payment" do
        if not is_binary(object["payment_intent"]), do: Repo.rollback(:invalid_payment)

        Grants.pack(
          checkout,
          "payment:" <> object["payment_intent"],
          timestamp(object["created"] || event["created"])
        )
      end

      {:ok, :processed}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_checkout}
    end
  end

  defp paid_checkout(_, _), do: {:ok, :unpaid}

  defp expire_checkout(object) do
    with {:ok, checkout} <- checkout_for(object["metadata"], object["customer"]),
         true <- checkout.stripe_id == object["id"] do
      if checkout.state == "pending" do
        checkout |> Changeset.change(state: "expired") |> Repo.update!()

        Repo.update_all(from(f in Founder, where: f.checkout_id == ^checkout.id and not f.paid),
          set: [reserved_until: nil]
        )
      end

      {:ok, :processed}
    else
      _ -> {:error, :invalid_checkout}
    end
  end

  defp mirror_subscription(object, event) do
    with {:ok, sub} <- refresh_subscription(object["customer"], object["id"], event["created"]) do
      FounderTerms.reconcile(sub)
      {:ok, :processed}
    end
  end

  def refresh_subscription(customer_id, id, event_created) do
    with %Customer{} <- lock_customer(customer_id),
         {:ok, current} <- Stripe.request(:get, "/subscriptions/" <> id),
         do: mirror_current(customer_id, id, current, event_created)
  end

  def mirror_current(customer_id, id, current, event_created) do
    with %Customer{} = customer <- lock_customer(customer_id),
         true <-
           current["id"] == id and current["customer"] == customer.stripe_id and
             current["livemode"] == false,
         {:ok, checkout} <- checkout_for(current["metadata"], current["customer"]),
         [item] <- get_in(current, ["items", "data"]),
         true <-
           get_in(item, ["price", "id"]) == checkout.offer["price_id"] and
             checkout.offer["mode"] == "subscription" do
      start = timestamp(item["current_period_start"] || current["current_period_start"])
      finish = timestamp(item["current_period_end"] || current["current_period_end"])
      if DateTime.compare(finish, start) != :gt, do: Repo.rollback(:invalid_subscription)

      attrs = %{
        id: current["id"],
        tenant_id: checkout.tenant_id,
        checkout_id: checkout.id,
        price_id: checkout.offer["price_id"],
        status: current["status"],
        period_start: start,
        period_end: finish,
        cancel_at_period_end: current["cancel_at_period_end"] == true,
        event_created: event_created,
        billing_anchor: timestamp(current["billing_cycle_anchor"])
      }

      sub =
        (Repo.get(Subscription, current["id"]) || %Subscription{})
        |> Subscription.changeset(attrs)
        |> Repo.insert_or_update!(force: true)

      if current["status"] in ["canceled", "unpaid", "incomplete_expired", "paused"],
        do: Grants.downgrade(checkout.tenant_id, current["id"], start, finish)

      {:ok, sub}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_subscription}
    end
  end

  defp paid_invoice(%{"status" => "paid", "total" => 0}, _event), do: {:ok, :unpaid}

  defp paid_invoice(%{"status" => "paid"} = invoice, event) do
    id =
      get_in(invoice, ["parent", "subscription_details", "subscription"]) ||
        invoice["subscription"]

    with %Customer{} = customer <- lock_customer(invoice["customer"]),
         %Subscription{} = sub <- Repo.get(Subscription, id),
         true <- sub.tenant_id == customer.tenant_id,
         {:ok, sub} <- refresh_subscription(customer.stripe_id, sub.id, event["created"]),
         :ok <- invoice_ready(sub),
         [line] <- get_in(invoice, ["lines", "data"]),
         true <-
           (get_in(line, ["pricing", "price_details", "price"]) || get_in(line, ["price", "id"])) ==
             sub.price_id,
         true <-
           line["quantity"] == 1 and
             not (get_in(line, ["parent", "subscription_item_details", "proration"]) ||
                    line["proration"] || false) do
      checkout = Repo.get!(Checkout, sub.checkout_id)
      start = timestamp(get_in(line, ["period", "start"]))
      finish = timestamp(get_in(line, ["period", "end"]))
      mark_founder_paid(checkout)

      period = FounderTerms.invoice(checkout, sub, invoice["id"], start, finish)
      Grants.subscription(checkout, period, sub.status in ["active", "trialing", "past_due"])

      {:ok, :processed}
    else
      nil -> {:error, :subscription_not_ready}
      false -> {:error, :invalid_invoice}
      {:error, _} = error -> error
      _ -> {:error, :invalid_invoice}
    end
  end

  defp paid_invoice(_, _), do: {:error, :invalid_invoice}

  defp invoice_ready(%Subscription{status: "incomplete"}), do: {:error, :subscription_not_ready}
  defp invoice_ready(_), do: :ok

  defp checkout_for(%{"checkout_id" => id}, customer_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Customer{} = customer <- lock_customer(customer_id),
         %Checkout{} = checkout <- Repo.get(Checkout, uuid),
         true <- checkout.tenant_id == customer.tenant_id do
      {:ok, checkout}
    else
      _ -> {:error, :checkout_not_found}
    end
  end

  defp checkout_for(_, _), do: {:error, :checkout_not_found}

  defp lock_customer(id) when is_binary(id),
    do: Repo.one(from c in Customer, where: c.stripe_id == ^id, lock: "FOR UPDATE")

  defp lock_customer(_), do: nil

  defp mark_founder_paid(checkout) do
    case Repo.get_by(Founder, checkout_id: checkout.id) do
      nil ->
        if checkout.offer["seat_limit"], do: Repo.rollback(:founder_reservation_missing)

      founder ->
        founder |> Changeset.change(paid: true, reserved_until: nil) |> Repo.update!()
    end
  end

  defp timestamp(value) when is_integer(value),
    do: DateTime.from_unix!(value * 1_000_000, :microsecond)

  defp timestamp(_), do: Repo.rollback(:invalid_timestamp)
end
