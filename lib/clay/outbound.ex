defmodule Clay.Outbound do
  @moduledoc """
  Transport options for outbound requests that can carry large bodies: model
  requests and their screening.

  OTP's TLS sender process keeps the last data it wrote, plaintext and
  ciphertext, until its next garbage collection, and a connection idling in a
  pool never collects. Each pooled connection would keep its last request body,
  outside the gateway's body budget, for as long as the pool keeps it.
  Hibernating after a short idle collects it.
  """

  @hibernate_after to_timeout(millisecond: 500)

  @doc "How long a TLS connection idles before it hibernates, the gateway's own listener included."
  def hibernate_after, do: @hibernate_after

  @doc "Mint transport options for a request to `url`. Plain HTTP takes none."
  def transport_opts(url) do
    case URI.parse(url) do
      %URI{scheme: "https"} -> [hibernate_after: @hibernate_after]
      _ -> []
    end
  end
end
