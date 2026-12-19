defmodule Clay.Observability.TestSink do
  @moduledoc false
  @behaviour Clay.Observability.Sink

  @impl Clay.Observability.Sink
  def emit_batch(batch, opts) do
    send(Keyword.fetch!(opts, :owner), {:metric_batch, self(), batch})

    if Keyword.get(opts, :block) do
      send(Keyword.fetch!(opts, :owner), {:sink_blocked, self()})

      receive do
        :release -> :ok
      end
    end

    if Keyword.get(opts, :fail), do: raise("sink failure with secret content")
    :ok
  end
end
