defmodule Clay.Billing.Catalog do
  @moduledoc "Configured offers. Checkout stores a snapshot so later edits cannot change a purchase."

  def all, do: Application.fetch_env!(:clay, :billing_catalog)

  def units, do: Application.fetch_env!(:clay, :billing_units)

  @doc """
  Formats an allowance quantity for people: at most one decimal place,
  rounded down so a balance never reads higher than it is.
  """
  def quantity(amount, kind \\ :ordinary) do
    amount = amount |> Decimal.new() |> Decimal.round(1, :down) |> Decimal.normalize()
    label = if kind == :fit, do: units()["fit_plural"], else: unit_label(amount)
    "#{Decimal.to_string(amount, :normal)} #{label}"
  end

  def cost(amount), do: Decimal.mult(Decimal.new(amount), Decimal.new(units()["cost_usd"]))

  def money(amount) do
    "$" <> (amount |> Decimal.new() |> Decimal.round(2) |> Decimal.to_string(:normal))
  end

  def offer_money(offer), do: money(Decimal.div(Decimal.new(offer["amount"]), 100))

  defp unit_label(amount),
    do: if(Decimal.equal?(amount, 1), do: units()["singular"], else: units()["plural"])

  def fetch(key) do
    with {:ok, offer} <- Map.fetch(all(), key),
         true <- valid?(offer) do
      {:ok, offer}
    else
      _ -> {:error, :unknown_offer}
    end
  end

  defp valid?(offer) do
    Enum.all?(~w(name product_id price_id currency), &(is_binary(offer[&1]) and offer[&1] != "")) and
      offer["mode"] in ~w(payment subscription) and offer["plan"] in ~w(credits pro) and
      is_integer(offer["amount"]) and offer["amount"] > 0 and
      is_integer(offer["months"]) and offer["months"] > 0 and
      positive_decimal?(offer["credits"]) and positive_decimal?(offer["fit_credits"]) and
      (is_nil(offer["seat_limit"]) or
         (is_integer(offer["seat_limit"]) and offer["seat_limit"] > 0))
  end

  defp positive_decimal?(value) when is_binary(value) do
    case Decimal.parse(value) do
      {%Decimal{coef: coefficient} = number, ""} when is_integer(coefficient) ->
        Decimal.compare(number, 0) == :gt and Decimal.equal?(number, Decimal.round(number, 9))

      _ ->
        false
    end
  end

  defp positive_decimal?(_), do: false
end
