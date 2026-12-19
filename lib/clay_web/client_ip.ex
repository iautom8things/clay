defmodule ClayWeb.ClientIP do
  @moduledoc """
  Resolves the client address for rate limits and Turnstile.

  Uses the transport peer unless that peer is a trusted proxy (the Cloudflare
  tunnel's loopback connection in hosted mode), which names the client in
  `CF-Connecting-IP`. Cloudflare overwrites that header at its edge, so a
  client cannot choose it. Peers outside `:trusted_proxy_ips` never get their
  headers read.
  """

  @header "cf-connecting-ip"

  def from_conn(conn), do: resolve(conn.remote_ip, conn.req_headers)

  @doc """
  `live_session` session callback. The tunnel hides the client from the
  WebSocket's connect info, so the dead render resolves it from the HTTP request
  and the signed LiveView session carries it to the connected mount.
  """
  def live_session(conn), do: %{"client_ip" => from_conn(conn)}

  def resolve(peer, headers) do
    with true <- peer in Application.get_env(:clay, :trusted_proxy_ips, []),
         {_, value} <- List.keyfind(headers, @header, 0),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(String.trim(value))) do
      ip
    else
      _ -> peer
    end
  end
end
