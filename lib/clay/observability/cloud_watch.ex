defmodule Clay.Observability.CloudWatch do
  @moduledoc "Formats CloudWatch requests without credentials, AWS dependencies or a default transport."
  @behaviour Clay.Observability.Sink
  alias Clay.Observability.Metrics

  # Abuse alarms read these from Clay/Security only.
  @security_only ["FitCreditClaimLimitBreaches"]

  # Untagged counters forwarded beside the metric catalog.
  @counters ~w(UsageBreakerTrips TemplateRoutes TemplateOffers TemplateOffersUsed TemplateOffersDeclined) ++
              @security_only

  @impl Clay.Observability.Sink
  def emit_batch(batch, opts) do
    if Keyword.get(opts, :enabled, false) == true do
      with environment when environment in ["production", "staging"] <- opts[:environment],
           {client, client_opts} when is_atom(client) and is_list(client_opts) <- opts[:client] do
        Enum.reduce_while(payloads(batch, environment), :ok, fn payload, :ok ->
          case client.put_metric_data(payload, client_opts) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)
      else
        _ -> {:error, :invalid_config}
      end
    else
      :ok
    end
  end

  def payloads(batch, environment) when environment in ["production", "staging"] do
    definitions = Map.new(Metrics.definitions(), &{&1.name, &1})

    definitions =
      Map.merge(definitions, Map.new(@counters, &{&1, %{kind: :sum, tags: []}}))

    data =
      for aggregate <- batch, definition = definitions[aggregate.name], definition != nil do
        dimensions = Metrics.labels(definition, aggregate.labels)
        datum(aggregate, definition, environment, dimensions)
      end

    rollups =
      for name <- ["GatewayRejections", "ReaperActions"],
          tagged = Enum.filter(data, &(&1["MetricName"] == name)),
          tagged != [] do
        %{
          "MetricName" => name,
          "Unit" => "Count",
          "Value" => Enum.sum(Enum.map(tagged, & &1["Value"])),
          "Dimensions" => dimensions(environment, %{})
        }
      end

    {alarms, data} = Enum.split_with(data, &(&1["MetricName"] in @security_only))
    security = Enum.filter(rollups, &(&1["MetricName"] == "GatewayRejections")) ++ alarms

    [%{"Namespace" => "Clay/Operations", "MetricData" => data ++ rollups}] ++
      if(security == [],
        do: [],
        else: [%{"Namespace" => "Clay/Security", "MetricData" => security}]
      )
  end

  defp datum(aggregate, definition, environment, labels) do
    unit =
      case aggregate.name do
        "QueueAge" -> "Seconds"
        name when name in ["TaskStartLatency", "ImagePullTime"] -> "Milliseconds"
        name when name in ["SandboxMinutes", "LedgerSpendRate"] -> "None"
        _ -> "Count"
      end

    value =
      case definition.kind do
        :gauge ->
          %{"Value" => aggregate.last}

        :sum ->
          %{"Value" => aggregate.sum}

        :distribution ->
          frequencies = aggregate.samples |> Enum.take(150) |> Enum.frequencies() |> Enum.sort()

          %{
            "Values" => Enum.map(frequencies, &elem(&1, 0)),
            "Counts" => Enum.map(frequencies, &elem(&1, 1))
          }
      end

    Map.merge(value, %{
      "MetricName" => aggregate.name,
      "Unit" => unit,
      "Dimensions" => dimensions(environment, labels)
    })
  end

  defp dimensions(environment, labels) do
    [%{"Name" => "Environment", "Value" => environment}] ++
      for {key, value} <- Enum.sort(labels),
          do: %{
            "Name" => if(key == :reason, do: "Reason", else: "Action"),
            "Value" => Atom.to_string(value)
          }
  end
end
