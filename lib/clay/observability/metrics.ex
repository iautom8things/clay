defmodule Clay.Observability.Metrics do
  @moduledoc "Bounded metric dimensions. Correlation IDs never become metric labels."
  import Telemetry.Metrics

  @reasons ~w(unauthorized draining recovery_required request_in_flight rate_limited byo_screening_limited memory_ceiling frame_too_large protocol_error invalid_resume invalid_join invalid_message inactive_session invalid_event invalid_payload sequence_conflict sequence_gap invalid_command_ack database_unavailable other)a
  @definitions [
    %{id: :queue_age, name: "QueueAge", unit: :second, kind: :gauge, tags: []},
    %{
      id: :task_start_latency,
      name: "TaskStartLatency",
      unit: :millisecond,
      kind: :distribution,
      tags: []
    },
    %{
      id: :image_pull_time,
      name: "ImagePullTime",
      unit: :millisecond,
      kind: :distribution,
      tags: []
    },
    %{id: :sandbox_minutes, name: "SandboxMinutes", unit: :minute, kind: :gauge, tags: []},
    %{
      id: :gateway_rejections,
      name: "GatewayRejections",
      unit: :unit,
      kind: :sum,
      tags: [:reason]
    },
    %{id: :tpm_used, name: "TPMUsed", unit: :unit, kind: :sum, tags: []},
    %{id: :ledger_spend_rate, name: "LedgerSpendRate", unit: :unit, kind: :gauge, tags: []},
    %{id: :reaper_actions, name: "ReaperActions", unit: :unit, kind: :sum, tags: [:action]},
    %{id: :failed_promotions, name: "FailedPromotions", unit: :unit, kind: :sum, tags: []},
    %{id: :web_5xx, name: "Web5xx", unit: :unit, kind: :sum, tags: []}
  ]

  def definitions, do: @definitions

  def fetch!(id),
    do: Enum.find(@definitions, &(&1.id == id)) || raise(ArgumentError, "unknown Clay metric")

  def reasons, do: @reasons

  def labels(definition, metadata) do
    Map.new(definition.tags, fn tag ->
      allowed =
        case tag do
          :reason -> @reasons
          :action -> [:stopped, :malformed, :expired, :error, :other]
        end

      value = Map.get(metadata, tag)
      {tag, if(value in allowed, do: value, else: :other)}
    end)
  end

  def metrics do
    Enum.map(@definitions, fn definition ->
      opts = [
        event_name: [:clay, :metric],
        measurement: :value,
        tags: definition.tags,
        unit: definition.unit,
        keep: &(&1.metric == definition.id)
      ]

      name = "clay." <> Atom.to_string(definition.id) <> ".value"

      case definition.kind do
        :gauge ->
          last_value(name, opts)

        :sum ->
          sum(name, opts)

        :distribution ->
          distribution(
            name,
            Keyword.put(opts, :reporter_options, buckets: [100, 500, 1000, 5000, 30_000, 60_000])
          )
      end
    end)
  end
end
