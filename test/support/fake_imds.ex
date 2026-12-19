defmodule Clay.FakeIMDS do
  @moduledoc """
  EC2's instance metadata service for `Clay.AWS.InstanceRole`, IMDSv2 only: a
  PUT that asks for a token TTL gets a session token, and a GET without a
  token it issued gets 401. The role is `clay-control`. `set/2` gives it keys
  (from `keys/4`), or `:down` answers every request with 503. Each request
  goes to the owner as `{:imds, method, path}`.
  """
  @behaviour Plug
  import Plug.Conn

  @role "clay-control"
  @credentials "/latest/meta-data/iam/security-credentials/"

  @doc "Starts the service with `keys` under the test's supervisor; returns its agent and URL."
  def start!(keys) do
    agent =
      ExUnit.Callbacks.start_supervised!(
        {Agent, fn -> %{keys: keys, tokens: MapSet.new()} end},
        id: {__MODULE__, make_ref()}
      )

    server = ExUnit.Callbacks.start_supervised!({__MODULE__, owner: self(), agent: agent})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {agent, "http://127.0.0.1:#{port}"}
  end

  def start_plug!(keys) do
    agent =
      ExUnit.Callbacks.start_supervised!(
        {Agent, fn -> %{keys: keys, tokens: MapSet.new()} end},
        id: {__MODULE__, make_ref()}
      )

    {agent, [plug: {__MODULE__, %{owner: self(), agent: agent}}]}
  end

  def child_spec(opts) do
    Bandit.child_spec(plug: {__MODULE__, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false)
    |> Map.put(:id, {__MODULE__, make_ref()})
  end

  def set(agent, keys), do: Agent.update(agent, &%{&1 | keys: keys})

  @doc "IMDS's document for the role's keys, expiring `seconds` from now."
  def keys(access_key_id, secret_access_key, session_token, seconds) do
    now = DateTime.utc_now(:second)

    %{
      "Code" => "Success",
      "LastUpdated" => DateTime.to_iso8601(now),
      "Type" => "AWS-HMAC",
      "AccessKeyId" => access_key_id,
      "SecretAccessKey" => secret_access_key,
      "Token" => session_token,
      "Expiration" => now |> DateTime.add(seconds) |> DateTime.to_iso8601()
    }
  end

  @impl Plug
  def init(opts), do: Map.new(opts)

  @impl Plug
  def call(conn, %{owner: owner, agent: agent}) do
    send(owner, {:imds, conn.method, conn.request_path})
    state = Agent.get(agent, & &1)

    cond do
      state.keys == :down ->
        send_resp(conn, 503, "")

      conn.method == "PUT" and conn.request_path == "/latest/api/token" and
          get_req_header(conn, "x-aws-ec2-metadata-token-ttl-seconds") != [] ->
        token = Base.encode16(:crypto.strong_rand_bytes(16))
        Agent.update(agent, &%{&1 | tokens: MapSet.put(&1.tokens, token)})
        send_resp(conn, 200, token)

      conn.method != "GET" or
          not Enum.any?(get_req_header(conn, "x-aws-ec2-metadata-token"), &(&1 in state.tokens)) ->
        send_resp(conn, 401, "")

      conn.request_path == @credentials ->
        send_resp(conn, 200, @role)

      conn.request_path == @credentials <> @role ->
        send_resp(conn, 200, Jason.encode!(state.keys))

      true ->
        send_resp(conn, 404, "")
    end
  end
end
