defmodule Clay.FakeSTS do
  @moduledoc """
  STS's AssumeRole for `Clay.AWS.AssumedRole`. It answers only POSTs signed
  for `sts` in us-east-1 with the instance role keys it was started with (from
  `Clay.FakeIMDS.keys/4`): their key id in the SigV4 credential and their
  session token in `x-amz-security-token`; anything else gets 403. `set/2`
  gives it the keys to hand out (from `keys/4`), `:down` answers 503,
  `:denied` 403 and `{:body, body}` that body with 200. Each request goes to the owner as
  `{:sts, form, access_key_id, session_token}`: its parameters and who signed it.
  """
  @behaviour Plug
  import Plug.Conn

  @doc "Starts the service under the test's supervisor; returns its agent and URL."
  def start!(signer, keys) do
    agent =
      ExUnit.Callbacks.start_supervised!({Agent, fn -> keys end}, id: {__MODULE__, make_ref()})

    server =
      ExUnit.Callbacks.start_supervised!(
        Bandit.child_spec(
          plug: {__MODULE__, owner: self(), agent: agent, signer: signer},
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false
        )
        |> Map.put(:id, {__MODULE__, make_ref()})
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {agent, "http://127.0.0.1:#{port}"}
  end

  def set(agent, keys), do: Agent.update(agent, fn _ -> keys end)

  @doc "AssumeRole's keys for the role, expiring `seconds` from now."
  def keys(access_key_id, secret_access_key, session_token, seconds) do
    %{
      access_key_id: access_key_id,
      secret_access_key: secret_access_key,
      session_token: session_token,
      expiration: DateTime.utc_now(:second) |> DateTime.add(seconds) |> DateTime.to_iso8601()
    }
  end

  @impl Plug
  def init(opts), do: Map.new(opts)

  @impl Plug
  def call(conn, %{owner: owner, agent: agent, signer: signer}) do
    {:ok, body, conn} = read_body(conn)
    form = URI.decode_query(body)
    [authorization] = get_req_header(conn, "authorization")

    [_, access_key_id] =
      Regex.run(~r"Credential=([^/]+)/\d{8}/us-east-1/sts/aws4_request", authorization) ||
        [nil, nil]

    token = List.first(get_req_header(conn, "x-amz-security-token"))
    send(owner, {:sts, form, access_key_id, token})

    signed? =
      conn.method == "POST" and access_key_id == signer["AccessKeyId"] and
        token == signer["Token"] and form["Action"] == "AssumeRole" and
        form["Version"] == "2011-06-15"

    case Agent.get(agent, & &1) do
      _ when not signed? -> send_resp(conn, 403, "")
      :down -> send_resp(conn, 503, "")
      :denied -> send_resp(conn, 403, "")
      {:body, body} -> send_resp(conn, 200, body)
      keys -> send_resp(conn, 200, response(form["RoleArn"], keys))
    end
  end

  defp response(role_arn, keys) do
    """
    <AssumeRoleResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
      <AssumeRoleResult>
        <AssumedRoleUser>
          <AssumedRoleId>AROAFAKE:clay-control</AssumedRoleId>
          <Arn>#{role_arn}/clay-control</Arn>
        </AssumedRoleUser>
        <Credentials>
          <AccessKeyId>#{keys.access_key_id}</AccessKeyId>
          <SecretAccessKey>#{keys.secret_access_key}</SecretAccessKey>
          <SessionToken>#{keys.session_token}</SessionToken>
          <Expiration>#{keys.expiration}</Expiration>
        </Credentials>
      </AssumeRoleResult>
      <ResponseMetadata><RequestId>fake</RequestId></ResponseMetadata>
    </AssumeRoleResponse>
    """
  end
end
