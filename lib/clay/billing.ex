defmodule Clay.Billing do
  @moduledoc "Checkout requests and verified billing state for a personal tenant."
  import Ecto.Query
  alias Ecto.Changeset
  alias Clay.{Accounts.User, Authz, Repo}

  alias Clay.Billing.{
    Catalog,
    Checkout,
    Customer,
    Founder,
    FounderTerms,
    Stripe,
    Subscription,
    Webhook
  }

  def checkout(scope, offer_key) do
    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         {:ok, offer} <- Catalog.fetch(offer_key) do
      Repo.transact(fn ->
        user = Repo.one!(from u in User, where: u.id == ^scope.user.id, lock: "FOR UPDATE")

        with {:ok, customer} <- customer(user) do
          Repo.one!(from c in Customer, where: c.tenant_id == ^user.tenant_id, lock: "FOR UPDATE")

          if offer["mode"] == "subscription" and
               Repo.exists?(
                 from s in Subscription,
                   where:
                     s.tenant_id == ^user.tenant_id and
                       s.status in ["active", "trialing", "past_due", "unpaid"]
               ) do
            Repo.rollback(:subscription_exists)
          end

          if offer["mode"] == "subscription" and
               Repo.exists?(
                 from c in Checkout,
                   as: :checkout,
                   where: c.tenant_id == ^user.tenant_id and c.state in ["pending", "paid"],
                   where: fragment("?->>'mode' = 'subscription'", c.offer),
                   where:
                     not exists(
                       from s in Subscription,
                         where: s.checkout_id == parent_as(:checkout).id,
                         where: s.status in ["canceled", "incomplete_expired", "paused"]
                     )
               ),
             do: Repo.rollback(:subscription_pending)

          expires = DateTime.utc_now() |> DateTime.add(1, :hour)

          checkout =
            Repo.insert!(%Checkout{
              tenant_id: user.tenant_id,
              offer_key: offer_key,
              offer: offer,
              expires_at: expires
            })

          reserve_founder(checkout, user)
          return_url = checkout_return_url(Stripe.config()[:return_url], checkout.id)

          form = [
            {"mode", offer["mode"]},
            {"customer", customer.stripe_id},
            {"line_items[0][price]", offer["price_id"]},
            {"line_items[0][quantity]", "1"},
            {"automatic_tax[enabled]", "true"},
            {"customer_update[address]", "auto"},
            {"billing_address_collection", "required"},
            {"payment_method_types[0]", "card"},
            {"success_url", return_url},
            {"cancel_url", return_url},
            {"expires_at", Integer.to_string(DateTime.to_unix(expires))},
            {"metadata[checkout_id]", checkout.id},
            {"client_reference_id", checkout.id}
          ]

          form =
            if offer["mode"] == "subscription",
              do: [{"subscription_data[metadata][checkout_id]", checkout.id} | form],
              else: form

          with {:ok, %{"id" => id, "url" => url, "livemode" => false}} <-
                 Stripe.request(:post, "/checkout/sessions", form, checkout.id),
               true <- is_binary(id) and is_binary(url) do
            checkout |> Changeset.change(stripe_id: id) |> Repo.update!()
            {:ok, %{id: id, url: url}}
          else
            {:error, reason} -> {:error, reason}
            _ -> {:error, :invalid_stripe_response}
          end
        end
      end)
    end
  end

  @doc "Reads payment confirmation for this tenant, never from browser return parameters."
  def payment_state(scope, checkout_id) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})
    query = from c in Checkout, where: c.tenant_id == ^scope.tenant_id

    query =
      if is_nil(checkout_id) do
        from c in query, order_by: [desc: c.expires_at], limit: 1
      else
        case Ecto.UUID.cast(checkout_id) do
          {:ok, id} -> from c in query, where: c.id == ^id
          :error -> from c in query, where: false
        end
      end

    case Repo.one(query) do
      %Checkout{state: "paid"} -> :confirmed
      _ -> :pending
    end
  end

  defp checkout_return_url(url, checkout_id) do
    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "") |> Map.put("checkout_id", checkout_id)
    URI.to_string(%{uri | query: URI.encode_query(query)})
  end

  @doc "Whether the tenant has a Stripe customer, which the portal needs."
  def portal?(scope) do
    :ok = Authz.authorize(scope, :read, {:tenant, scope.tenant_id})
    Repo.get(Customer, scope.tenant_id) != nil
  end

  def portal(scope) do
    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         %Customer{} = customer <- Repo.get(Customer, scope.tenant_id),
         {:ok, %{"url" => url}} <-
           Stripe.request(:post, "/billing_portal/sessions", [
             {"customer", customer.stripe_id},
             {"return_url", Stripe.config()[:return_url]}
           ]) do
      {:ok, url}
    else
      nil -> {:error, :customer_not_found}
      {:error, _} = error -> error
      _ -> {:error, :invalid_stripe_response}
    end
  end

  @doc "Accepts only a signed raw Stripe test-mode event. All event effects share one transaction."
  def receive_webhook(body, signature) do
    with {:ok, event} <- Webhook.verify(body, signature, Stripe.config()[:webhook_secret]) do
      Repo.transact(fn ->
        {count, _} =
          Repo.insert_all(
            "billing_events",
            [%{id: event["id"], type: event["type"], created: event["created"]}],
            on_conflict: :nothing
          )

        if count == 0, do: {:ok, :duplicate}, else: Clay.Billing.Events.apply(event)
      end)
    end
  end

  @doc "Records a trusted invitation. Inviting alone reserves no seat and grants no entitlement."
  def invite_founder(%User{} = user, key, invited_at \\ DateTime.utc_now()) do
    with {:ok, %{"seat_limit" => _}} <- Catalog.fetch(key) do
      Repo.transact(fn ->
        user = Repo.one!(from u in User, where: u.id == ^user.id, lock: "FOR UPDATE")

        case Repo.get_by(Founder, tenant_id: user.tenant_id, offer_key: key) do
          nil -> {:ok, insert_invitation(user, key, invited_at)}
          founder -> {:ok, founder}
        end
      end)
    else
      _ -> {:error, :not_founder_offer}
    end
  end

  @doc "Counts sold seats and pending Checkout reservations separately."
  def founder_seats(key) do
    Repo.one(
      from f in Founder,
        where: f.offer_key == ^key,
        select: %{
          sold: filter(count(f.id), f.paid),
          reserved: filter(count(f.id), not f.paid and not is_nil(f.reserved_until))
        }
    )
  end

  @doc false
  def record_login(user, now) do
    Repo.one(from c in Customer, where: c.tenant_id == ^user.tenant_id, lock: "FOR UPDATE")

    for founder <-
          Repo.all(
            from f in Founder,
              where:
                f.tenant_id == ^user.tenant_id and f.invited_at <= ^now and
                  is_nil(f.first_login_at)
          ) do
      starts_at =
        if DateTime.compare(founder.starts_at, now) == :gt, do: now, else: founder.starts_at

      updated =
        founder |> Changeset.change(first_login_at: now, starts_at: starts_at) |> Repo.update!()

      if starts_at != founder.starts_at, do: FounderTerms.reschedule(updated)
    end
  end

  @doc false
  def customer(user) do
    case Repo.get(Customer, user.tenant_id) do
      nil ->
        with {:ok, %{"id" => id}} <-
               Stripe.request(
                 :post,
                 "/customers",
                 [{"email", user.email}, {"metadata[tenant_id]", user.tenant_id}],
                 "customer:" <> user.tenant_id
               ) do
          {:ok, Repo.insert!(%Customer{tenant_id: user.tenant_id, stripe_id: id})}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_stripe_response}
        end

      customer ->
        {:ok, customer}
    end
  end

  defp reserve_founder(%Checkout{offer: %{"seat_limit" => limit}} = checkout, user) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "founder:" <> checkout.offer_key
    ])

    seats = founder_seats(checkout.offer_key)
    founder = Repo.get_by(Founder, tenant_id: user.tenant_id, offer_key: checkout.offer_key)
    now = DateTime.utc_now()

    if founder &&
         (founder.paid ||
            not is_nil(founder.reserved_until)),
       do: Repo.rollback(:founder_already_reserved)

    if seats.sold + seats.reserved >= limit, do: Repo.rollback(:founder_sold_out)
    founder = founder || insert_invitation(user, checkout.offer_key, now)

    founder
    |> Changeset.change(checkout_id: checkout.id, reserved_until: checkout.expires_at)
    |> Repo.update!()
  end

  defp reserve_founder(_, _), do: :ok

  defp insert_invitation(user, key, invited_at) do
    first_login =
      if user.confirmed_at && DateTime.compare(user.confirmed_at, invited_at) != :lt,
        do: Map.put(user.confirmed_at, :microsecond, {0, 6})

    deadline = DateTime.add(invited_at, 30, :day)

    starts_at =
      if first_login && DateTime.compare(first_login, deadline) == :lt,
        do: first_login,
        else: deadline

    Repo.insert!(%Founder{
      tenant_id: user.tenant_id,
      offer_key: key,
      invited_at: invited_at,
      first_login_at: first_login,
      starts_at: starts_at
    })
  end
end
