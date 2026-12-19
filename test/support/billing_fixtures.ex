defmodule Clay.BillingFixtures do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl Plug
  def init(state), do: state

  @impl Plug
  def call(conn, state) do
    {:ok, body, conn} = read_body(conn)
    form = URI.decode_query(body)

    Agent.update(
      state,
      &Map.update!(&1, :requests, fn requests ->
        [{conn.method, conn.request_path, conn.req_headers, form} | requests]
      end)
    )

    response =
      case {conn.method, conn.request_path} do
        {"POST", "/v1/customers"} ->
          %{"id" => "cus_" <> form["metadata[tenant_id]"], "livemode" => false}

        {"POST", "/v1/checkout/sessions"} ->
          %{
            "id" =>
              "cs_test_" <>
                (form["metadata[checkout_id]"] ||
                   form["metadata[trial_id]"] <> ":" <> form["mode"]),
            "livemode" => false,
            "url" => "https://checkout.stripe.com/c/pay/test"
          }

        {"POST", "/v1/billing_portal/sessions"} ->
          %{"id" => "bps_test", "url" => "https://billing.stripe.com/p/session/test"}

        {"POST", "/v1/subscriptions/" <> id} ->
          Agent.get_and_update(state, fn data ->
            sub =
              data.subscriptions
              |> Map.fetch!(id)
              |> Map.put("trial_end", String.to_integer(form["trial_end"]))

            {sub, put_in(data, [:subscriptions, id], sub)}
          end)

        {"GET", "/v1/subscriptions/" <> id} ->
          Agent.get(state, &Map.fetch!(&1.subscriptions, id))

        {"POST", "/v1/refunds"} ->
          %{
            "id" => "re_test_" <> form["metadata[trial_id]"],
            "object" => "refund",
            "livemode" => false,
            "status" => "succeeded",
            "payment_intent" => form["payment_intent"]
          }

        {"GET", "/v1/setup_intents/" <> id} ->
          Agent.get(state, &Map.fetch!(&1.intents, id))

        {"GET", "/v1/payment_intents/" <> id} ->
          Agent.get(state, &Map.fetch!(&1.intents, id))
      end

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(response))
  end

  def session(checkout, customer, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => checkout.stripe_id,
        "object" => "checkout.session",
        "livemode" => false,
        "customer" => customer.stripe_id,
        "metadata" => %{"checkout_id" => checkout.id},
        "mode" => checkout.offer["mode"],
        "payment_status" => "paid",
        "payment_intent" => "pi_" <> checkout.id,
        "created" => System.system_time(:second)
      },
      attrs
    )
  end

  @doc "A card as Stripe reports it on a PaymentMethod or Charge."
  def card(attrs \\ %{}) do
    Map.merge(
      %{
        "brand" => "visa",
        "funding" => "credit",
        "fingerprint" => "fp_" <> Ecto.UUID.generate(),
        "checks" => %{"cvc_check" => "pass"}
      },
      attrs
    )
  end

  def setup_intent(trial_id, customer, card) do
    %{
      "id" => "seti_" <> Ecto.UUID.generate(),
      "object" => "setup_intent",
      "livemode" => false,
      "status" => "succeeded",
      "customer" => customer,
      "metadata" => %{"trial_id" => trial_id},
      "payment_method" => %{"id" => "pm_test", "card" => card}
    }
  end

  def payment_intent(trial_id, card, outcome, charge \\ %{}) do
    %{
      "id" => "pi_" <> Ecto.UUID.generate(),
      "object" => "payment_intent",
      "livemode" => false,
      "status" => "succeeded",
      "metadata" => %{"trial_id" => trial_id},
      "latest_charge" =>
        Map.merge(
          %{
            "id" => "ch_test",
            "outcome" => outcome,
            "refunded" => false,
            "payment_method_details" => %{"card" => card}
          },
          charge
        )
    }
  end

  def trial_session(trial, customer, attrs) do
    Map.merge(
      %{
        "id" => trial.stripe_session_id,
        "object" => "checkout.session",
        "livemode" => false,
        "customer" => customer.stripe_id,
        "metadata" => %{"trial_id" => trial.id},
        "status" => "complete"
      },
      attrs
    )
  end

  def subscription(checkout, customer, attrs \\ %{}) do
    start = DateTime.utc_now(:second) |> DateTime.add(-10, :second)
    finish = DateTime.shift(start, month: checkout.offer["months"])

    Map.merge(
      %{
        "id" => "sub_" <> checkout.id,
        "object" => "subscription",
        "livemode" => false,
        "customer" => customer.stripe_id,
        "metadata" => %{"checkout_id" => checkout.id},
        "status" => "active",
        "billing_cycle_anchor" => DateTime.to_unix(start),
        "cancel_at_period_end" => false,
        "items" => %{
          "data" => [
            %{
              "id" => "si_test",
              "quantity" => 1,
              "price" => %{"id" => checkout.offer["price_id"]},
              "current_period_start" => DateTime.to_unix(start),
              "current_period_end" => DateTime.to_unix(finish)
            }
          ]
        }
      },
      attrs
    )
  end

  def invoice(subscription, attrs \\ %{}) do
    [item] = subscription["items"]["data"]

    Map.merge(
      %{
        "id" => "in_" <> subscription["id"],
        "object" => "invoice",
        "livemode" => false,
        "status" => "paid",
        "customer" => subscription["customer"],
        "parent" => %{
          "type" => "subscription_details",
          "subscription_details" => %{"subscription" => subscription["id"]}
        },
        "lines" => %{
          "has_more" => false,
          "data" => [
            %{
              "id" => "il_test",
              "quantity" => 1,
              "pricing" => %{"price_details" => %{"price" => item["price"]["id"]}},
              "parent" => %{
                "subscription_item_details" => %{
                  "subscription" => subscription["id"],
                  "proration" => false
                }
              },
              "period" => %{
                "start" => item["current_period_start"],
                "end" => item["current_period_end"]
              }
            }
          ]
        }
      },
      attrs
    )
  end

  def event(type, object, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => "evt_" <> Ecto.UUID.generate(),
        "type" => type,
        "created" => System.system_time(:second),
        "livemode" => false,
        "data" => %{"object" => object}
      },
      attrs
    )
  end

  def sign(body, secret \\ "whsec_local_fixture", timestamp \\ System.system_time(:second)) do
    digest =
      :crypto.mac(:hmac, :sha256, secret, "#{timestamp}.#{body}") |> Base.encode16(case: :lower)

    "t=#{timestamp},v1=#{digest}"
  end
end
