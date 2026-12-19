defmodule Clay.Runner.Payload do
  @moduledoc false

  @max_bytes 65_536

  def encode(kind, payload, direction \\ :event) do
    with :ok <- Clay.Runner.Protocol.payload(direction, kind, payload),
         {:ok, body} <- Jason.encode(payload),
         true <- byte_size(body) <= @max_bytes do
      {:ok, body}
    else
      _ -> {:error, :invalid_payload}
    end
  end
end
