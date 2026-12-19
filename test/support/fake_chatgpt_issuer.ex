defmodule Clay.FakeChatGPTIssuer do
  @moduledoc """
  Sign in with ChatGPT's authorization, token, discovery, JWKS and revocation
  endpoints for the Clay Local acceptance run. Authorization approves at once:
  a registration gets the client `app_local` on its callback, a sign-in again
  with that client gets no `client_id` back. The code carries the attempt's
  nonce into the signed ID token for `owner@example.com`. Every request goes to
  `owner` as `{:issuer_request, path, params}`, with query and form parameters
  merged.
  """
  @behaviour Plug
  import Plug.Conn

  alias Clay.ChatGPTTokens

  @client "app_local"

  def child_spec(opts) do
    Bandit.child_spec(plug: {__MODULE__, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    |> Map.put(:id, {__MODULE__, make_ref()})
  end

  def port(server) do
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  @impl Plug
  def init(opts), do: Map.new(opts)

  @impl Plug
  def call(conn, %{owner: owner}) do
    {:ok, body, conn} = read_body(conn)
    form = URI.decode_query(body, URI.decode_query(conn.query_string))
    send(owner, {:issuer_request, conn.request_path, form})
    # The container reaches this issuer as host.docker.internal, which is its `iss`.
    [host] = get_req_header(conn, "host")
    issuer = "http://" <> host

    case conn.request_path do
      "/api/accounts/authorize" ->
        approval =
          if form["client_id"] == "dynamic_agent_client",
            do: [code: form["nonce"], state: form["state"], client_id: @client],
            else: [code: form["nonce"], state: form["state"]]

        conn
        |> put_resp_header("location", form["redirect_uri"] <> "?" <> URI.encode_query(approval))
        |> send_resp(302, "")

      "/api/accounts/oauth/token" ->
        json(conn, tokens(form, issuer))

      "/.well-known/openid-configuration" ->
        json(conn, ChatGPTTokens.discovery(issuer))

      "/.well-known/jwks.json" ->
        json(conn, ChatGPTTokens.jwks())

      "/oauth/revoke" ->
        send_resp(conn, 200, "")

      _ ->
        send_resp(conn, 404, "")
    end
  end

  defp tokens(form, issuer) do
    id_token =
      if form["grant_type"] == "authorization_code" do
        ChatGPTTokens.id_token(%{
          "iss" => issuer,
          "aud" => form["client_id"],
          "sub" => "user-local",
          "email" => "owner@example.com",
          "nonce" => form["code"]
        })
      end

    %{
      "access_token" => "plan-access-" <> form["grant_type"],
      "refresh_token" => "plan-refresh",
      "id_token" => id_token,
      "token_type" => "Bearer",
      "expires_in" => 3600,
      "scope" => "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    }
  end

  defp json(conn, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
end
