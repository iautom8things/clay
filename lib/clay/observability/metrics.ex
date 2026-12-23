defmodule Clay.Observability.Metrics do
  @moduledoc "Clay's metrics. Correlation IDs never become metric labels."
  import Telemetry.Metrics

  @definitions [
    %{id: :queue_age, name: "QueueAge", unit: :second, kind: :gauge},
    %{id: :web_5xx, name: "Web5xx", unit: :unit, kind: :sum}
  ]

  def definitions, do: @definitions

  def fetch!(id),
    do: Enum.find(@definitions, &(&1.id == id)) || raise(ArgumentError, "unknown Clay metric")

  def metrics do
    Enum.map(@definitions, fn definition ->
      opts = [
        event_name: [:clay, :metric],
        measurement: :value,
        unit: definition.unit,
        keep: &(&1.metric == definition.id)
      ]

      name = "clay." <> Atom.to_string(definition.id) <> ".value"

      case definition.kind do
        :gauge -> last_value(name, opts)
        :sum -> sum(name, opts)
      end
    end)
  end
end
