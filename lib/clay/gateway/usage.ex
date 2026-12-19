defmodule Clay.Gateway.Usage do
  @moduledoc "Records usage from the trusted Responses API terminal event, never worker messages."

  def record(reservation, %{credits: %Decimal{} = credits} = terminal) do
    usage =
      terminal |> Map.get(:usage) |> counts() |> Map.put("estimated_cost_usd", cost(credits))

    Clay.Observability.provider_usage(reservation, usage)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def record(_, _), do: :ok

  defp counts(%{"input_tokens" => input, "output_tokens" => output} = usage) do
    cached =
      case usage["input_tokens_details"] do
        nil -> 0
        %{} = details -> Map.get(details, "cached_tokens", 0)
        _ -> :invalid
      end

    if Enum.all?([input, output, cached], &Clay.Observability.valid_token_count?/1) and
         cached <= input do
      %{
        "ordinary_input" => input - cached,
        "cache_write" => 0,
        "cache_read" => cached,
        "output" => output
      }
    else
      %{}
    end
  end

  defp counts(_), do: %{}

  defp cost(credits) do
    if Decimal.compare(credits, 0) in [:eq, :gt] and
         Decimal.compare(credits, "100000000000") != :gt,
       do: credits |> Decimal.mult("0.04") |> Decimal.to_float()
  rescue
    Decimal.Error -> nil
  end
end
