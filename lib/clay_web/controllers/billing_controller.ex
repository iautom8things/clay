defmodule ClayWeb.BillingController do
  use ClayWeb, :controller
  alias Clay.{Authz, Billing}

  def checkout(conn, %{"offer" => offer} = params) do
    scope = conn.assigns.current_scope

    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         :ok <-
           Clay.Admission.authorize(
             :checkout,
             scope,
             ClayWeb.ClientIP.from_conn(conn),
             params["cf-turnstile-response"]
           ),
         {:ok, %{url: url}} <- Billing.checkout(scope, offer) do
      redirect(conn, external: url)
    else
      _ -> unavailable(conn, "Checkout unavailable")
    end
  end

  def checkout(conn, _),
    do: conn |> put_status(:unprocessable_entity) |> json(%{error: "Select an offer"})

  def trial(conn, params) do
    scope = conn.assigns.current_scope
    ip = ClayWeb.ClientIP.from_conn(conn)
    {conn, device} = ClayWeb.DeviceCookie.fetch(conn)

    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         :ok <- Clay.Admission.authorize(:trial, scope, ip, params["cf-turnstile-response"]),
         {:ok, %{url: url}} <- Billing.Trials.start(scope, ip, device) do
      redirect(conn, external: url)
    else
      {:error, :trial_used} ->
        unavailable(conn, "This account, email or card already had a trial")

      {:error, :not_eligible} ->
        unavailable(conn, "This account already has a pack or Pro, so it can't start a trial")

      _ ->
        unavailable(conn, "The card check is unavailable")
    end
  end

  def portal(conn, _) do
    scope = conn.assigns.current_scope

    with :ok <- Authz.authorize(scope, :write, {:tenant, scope.tenant_id}),
         {:ok, url} <- Billing.portal(scope) do
      redirect(conn, external: url)
    else
      {:error, :customer_not_found} -> nothing_to_manage(conn)
      _ -> unavailable(conn, "Portal unavailable")
    end
  end

  def return(conn, params) do
    :ok =
      Authz.authorize(
        conn.assigns.current_scope,
        :read,
        {:tenant, conn.assigns.current_scope.tenant_id}
      )

    cond do
      html?(conn) and params["trial"] == "1" ->
        redirect(conn, to: ~p"/usage")

      html?(conn) ->
        query = Map.take(params, ["checkout_id"]) |> Map.put("payment", "pending")
        redirect(conn, to: ~p"/usage?#{query}")

      true ->
        json(conn, %{message: "Payment updates arrive through verified webhooks."})
    end
  end

  defp html?(conn),
    do: Enum.any?(get_req_header(conn, "accept"), &String.contains?(&1, "text/html"))

  defp unavailable(conn, message) do
    if html?(conn),
      do:
        conn
        |> put_flash(:error, message <> ". Your balance hasn't changed. Please try again.")
        |> redirect(to: ~p"/usage"),
      else: conn |> put_status(:unprocessable_entity) |> json(%{error: message})
  end

  defp nothing_to_manage(conn) do
    if html?(conn),
      do:
        conn
        |> put_flash(:info, "No billing to manage yet")
        |> redirect(to: ~p"/usage"),
      else: conn |> put_status(:unprocessable_entity) |> json(%{error: "No billing account"})
  end

  def webhook(conn, _) do
    :ok = Authz.authorize(nil, :write, :public)
    body = IO.iodata_to_binary(conn.private[:stripe_raw_body] || [])

    signature =
      case get_req_header(conn, "stripe-signature") do
        [header] -> header
        _ -> nil
      end

    case Billing.receive_webhook(body, signature) do
      {:ok, _} ->
        json(conn, %{received: true})

      {:error, :invalid_webhook} ->
        conn |> put_status(:bad_request) |> json(%{error: "Invalid webhook"})

      {:error, _} ->
        conn |> put_status(:service_unavailable) |> json(%{error: "Retry webhook"})
    end
  end
end
