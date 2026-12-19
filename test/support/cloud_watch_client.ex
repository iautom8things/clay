defmodule Clay.Observability.TestCloudWatchClient do
  @moduledoc false
  @behaviour Clay.Observability.CloudWatch.Client

  @impl Clay.Observability.CloudWatch.Client
  def put_metric_data(payload, opts) do
    send(Keyword.fetch!(opts, :owner), {:put_metric_data, payload})
    Keyword.get(opts, :result, :ok)
  end
end
