defmodule Clay.Observability.Redactor do
  @moduledoc "Logger primary filter. Only approved event fields survive, including in OTP reports."

  @numbers ~w(duration_ms status ordinary_input cache_write cache_read output cache_read_share cost_usd count threshold_credits admitted_credits)a
  @ids ~w(tenant_id project_id session_id job_id)a
  @events ~w(stage_finished provider_usage metric_sink_failed scene_invalid request_finished trial_refund_failed trial_charge_without_outcome mirror_refused mirror_retry mirror_evicted project_create_failed worker_settle_cut worker_model_cut_failed worker_settings_left_out aws_credentials_failed aws_assume_role_failed gateway_thread_full main_moved_outside_copy)a

  def install do
    case :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, nil}) do
      :ok -> :ok
      {:error, {:already_exist, _}} -> :ok
      error -> error
    end
  end

  def filter(%{msg: message, meta: metadata} = event, _) do
    metadata =
      Map.take(
        metadata,
        @numbers ++
          @ids ++
          [
            :event,
            :stage,
            :outcome,
            :upstream_outcome,
            :settlement_outcome,
            :method,
            :mfa,
            :pid,
            :gl,
            :time,
            :domain,
            :request_id,
            :report_cb
          ]
      )

    %{
      event
      | msg: message(message),
        meta: Map.new(metadata, fn {key, value} -> {key, metadata(key, value)} end)
    }
  end

  defp message({:report, report}), do: {:report, scrub(report)}
  defp message({:string, "Usage breaker tripped"} = message), do: message
  defp message({:string, "Gateway stopped without successful drain"} = message), do: message
  defp message(_), do: {:string, "[REDACTED]"}

  defp scrub(report) when is_map(report) do
    allowed =
      Map.take(
        report,
        @numbers ++
          @ids ++ [:event, :stage, :outcome, :upstream_outcome, :settlement_outcome, :method]
      )

    result = Map.new(allowed, fn {key, value} -> {key, field(key, value)} end)

    if map_size(allowed) < map_size(report),
      do: Map.put(result, :redacted, "[REDACTED]"),
      else: result
  end

  defp scrub(report) when is_list(report) do
    if Keyword.keyword?(report), do: report |> Map.new() |> scrub(), else: "[REDACTED]"
  end

  defp scrub(_), do: "[REDACTED]"

  defp field(key, value) when key in @numbers and is_number(value), do: value
  defp field(key, %Decimal{} = value) when key in @numbers, do: Decimal.to_string(value)
  defp field(key, value) when key in @ids, do: id(value)
  defp field(:event, value) when value in @events, do: value

  defp field(:method, value)
       when value in ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"], do: value

  defp field(:stage, value),
    do: if(value in Clay.Observability.stages(), do: value, else: "[REDACTED]")

  defp field(key, value) when key in [:outcome, :upstream_outcome, :settlement_outcome],
    do: if(value in Clay.Observability.outcomes(), do: value, else: "[REDACTED]")

  defp field(_, nil), do: nil
  defp field(_, _), do: "[REDACTED]"

  defp metadata(:mfa, {module, function, arity})
       when is_atom(module) and is_atom(function) and is_integer(arity),
       do: {module, function, arity}

  defp metadata(key, value)
       when key in [:pid, :gl, :time] and (is_pid(value) or is_integer(value)), do: value

  defp metadata(:domain, value) when is_list(value), do: Enum.filter(value, &is_atom/1)

  defp metadata(:request_id, value) when is_binary(value) do
    :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
  end

  defp metadata(:report_cb, _), do: &__MODULE__.format_report/1
  defp metadata(key, value), do: field(key, value)

  def format_report(report), do: {~c"~tp", [report]}

  defp id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
