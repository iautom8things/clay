defmodule Clay.Observability.CloudWatch.Client do
  @moduledoc "Injectable PutMetricData transport for the configured CloudWatch sink."
  @callback put_metric_data(map(), keyword()) :: :ok | {:error, term()}
end
