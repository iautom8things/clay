defmodule ClayGateway.KillSwitchTest do
  # shared: application config session_signing_key is global
  use Clay.GatewayCase, async: false
  @moduletag area: :runner
  alias Ecto.Adapters.SQL.Sandbox
  alias Clay.Accounts.Scope
  alias Clay.Gateway.{Limits, Streams}

  test "committed revocation refuses HTTP model requests and runner calls through the restricted gateway login" do
    start_supervised!(Limits)
    start_supervised!({Task.Supervisor, name: Clay.Gateway.StreamSupervisor})
    start_supervised!(Streams)
    start_supervised!({Clay.Gateway.Drain, name: Clay.Gateway.Drain})
    start_supervised!(ClayGateway.Endpoint)
    server = start_supervised!({Bandit, plug: ClayGateway.Endpoint, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    previous = Application.fetch_env(:clay, :session_signing_key)
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    {admin, session} =
      Sandbox.unboxed_run(Clay.Repo, fn ->
        {:ok, admin} = Clay.Accounts.set_user_role(Clay.AccountsFixtures.user_fixture(), :admin)
        {admin, Clay.RunnerFixtures.session_fixture()}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Clay.Repo, fn ->
        {:ok, _} = Clay.KillSwitch.resume(Scope.for_user(admin))
        Clay.Repo.delete!(Clay.Repo.get!(Clay.Sessions.Session, session.id))
        Clay.Repo.delete!(admin)
        Clay.Repo.delete!(Clay.Repo.get!(Clay.Accounts.Tenant, admin.tenant_id))
      end)

      case previous do
        {:ok, value} -> Application.put_env(:clay, :session_signing_key, value)
        :error -> Application.delete_env(:clay, :session_signing_key)
      end
    end)

    {:ok, token} = Clay.Sessions.Capability.mint(session)
    assert {:ok, _} = Clay.Gateway.RunnerAuth.verify(token, "127.0.0.1")
    params = %{"capability" => token}
    peer = %{peer_data: %{address: {127, 0, 0, 1}}}
    assert {:ok, _} = ClayGateway.RunnerSocket.connect(params, %Phoenix.Socket{}, peer)

    started = System.monotonic_time(:millisecond)

    assert {:ok, %{pending_attempts: []}} =
             Sandbox.unboxed_run(Clay.Repo, fn ->
               Clay.KillSwitch.activate(Scope.for_user(admin))
             end)

    assert {:error, :unauthorized} = Clay.Gateway.RunnerAuth.verify(token, "127.0.0.1")
    assert :error = ClayGateway.RunnerSocket.connect(params, %Phoenix.Socket{}, peer)
    assert {:error, :inactive_session} = Clay.Runner.session_state(Clay.Gateway.Repo, session.id)

    assert {:error, "inactive_session"} =
             Clay.Runner.append(Clay.Gateway.Repo, session.id, 1, "progress", %{
               "text" => "blocked"
             })

    assert {:ok, %{status: 401}} =
             Req.post("http://127.0.0.1:#{port}/v1/responses",
               headers: [{"authorization", "Bearer " <> token}],
               json: %{},
               retry: false
             )

    assert System.monotonic_time(:millisecond) - started < to_timeout(second: 60)
  end
end
