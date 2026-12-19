defmodule Clay.Billing.Webhook do
  @moduledoc "Verifies Stripe signatures over raw bytes before decoding the event."

  def verify(body, header, secret, now \\ System.system_time(:second))

  def verify(body, header, secret, now)
      when is_binary(header) and is_binary(secret) and byte_size(secret) > 0 do
    parts = header |> String.split(",") |> Enum.map(&String.split(&1, "=", parts: 2))
    timestamps = for ["t", value] <- parts, do: value
    signatures = for ["v1", value] <- parts, do: value

    with [timestamp] <- timestamps,
         {time, ""} <- Integer.parse(timestamp),
         true <- abs(now - time) <= 300,
         expected =
           :crypto.mac(:hmac, :sha256, secret, timestamp <> "." <> body)
           |> Base.encode16(case: :lower),
         true <-
           Enum.any?(
             signatures,
             &(byte_size(&1) == byte_size(expected) and Plug.Crypto.secure_compare(&1, expected))
           ),
         {:ok,
          %{
            "id" => id,
            "type" => type,
            "created" => created,
            "livemode" => false,
            "data" => %{"object" => object}
          } = event} <- Jason.decode(body),
         true <-
           is_binary(id) and byte_size(id) > 0 and is_binary(type) and is_integer(created) and
             is_map(object) do
      {:ok, event}
    else
      _ -> {:error, :invalid_webhook}
    end
  end

  def verify(_, _, _, _), do: {:error, :invalid_webhook}
end
