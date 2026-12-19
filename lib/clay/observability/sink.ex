defmodule Clay.Observability.Sink do
  @moduledoc "Receives bounded interval aggregates. Calls run independently with a reporter deadline."
  @callback emit_batch([map()], keyword()) :: :ok | {:error, term()}
end
