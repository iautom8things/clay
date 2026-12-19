defmodule Clay.RuntimeRecoveryTest do
  # shared: the application RuntimeRecovery process is suspended and restarted
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @tag spec: [
         "clay.local_service.recovery",
         "clay.project_access.browser_sessions",
         "agents.proposals.pick"
       ]
  @tag capture_log: true
  test "unfinished recovery holds requests until all phases finish" do
    caller = self()
    gate = start_supervised!({Agent, fn -> false end})
    booted_at = DateTime.utc_now()
    on_exit(&Clay.RuntimeRecovery.reset/0)

    recovery =
      start_supervised!(
        Clay.RuntimeRecovery.child_spec(
          name: Clay.RuntimeRecovery,
          retry_ms: 1,
          recoveries: [
            {__MODULE__, :completed, [caller, :jobs]},
            {__MODULE__, :wait_for_database, [caller, gate, booted_at]},
            {__MODULE__, :completed, [caller, :photos]}
          ]
        )
      )

    monitor = Process.monitor(recovery)
    assert_receive {:completed, :jobs}
    assert_receive {:waiting, ^booted_at}
    assert Clay.RuntimeRecovery.pending?()

    {response, false} = ClayWeb.EndpointIsolation.before_dispatch(Plug.Test.conn(:get, "/"))

    assert response.status == 503
    assert Plug.Conn.get_resp_header(response, "refresh") == ["5"]
    assert Plug.Conn.get_resp_header(response, "retry-after") == ["5"]
    document = LazyHTML.from_document(response.resp_body)
    assert Enum.count(LazyHTML.query(document, "#clay-starting")) == 1

    socket_request = Plug.Test.conn(:get, "/live/websocket")
    socket_response = ClayWeb.Endpoint.call(socket_request, ClayWeb.Endpoint.init([]))
    assert socket_response.status == 503

    asset = Plug.Test.conn(:get, "/assets/css/app.css")
    public_asset = ClayWeb.Plugs.RuntimeReady.call(asset, [])
    private_asset = ClayWeb.Plugs.RuntimeReady.call(asset, public_static: false, page: false)
    refute public_asset.halted
    assert private_asset.status == 503

    download =
      ClayWeb.Plugs.DownloadOrigin.call(Plug.Test.conn(:get, "/download/pending"),
        download_only: true
      )

    assert download.status == 503
    health = ClayWeb.Plugs.Health.call(Plug.Test.conn(:get, "/health"), [])
    assert health.status == 503
    Agent.update(gate, fn _ -> true end)
    assert_receive {:recovered, ^booted_at}
    assert_receive {:completed, :photos}
    assert_receive {:DOWN, ^monitor, :process, ^recovery, :normal}
    assert :ok = Clay.RuntimeRecovery.await()
    refute Clay.RuntimeRecovery.pending?()
    refute_receive {:completed, :jobs}
  end

  def completed(caller, step), do: send(caller, {:completed, step})

  @tag spec: "clay.local_service.recovery"
  @tag capture_log: true
  test "an unexpected recovery failure keeps the readiness barrier closed" do
    on_exit(&Clay.RuntimeRecovery.reset/0)

    recovery =
      start_supervised!(
        Clay.RuntimeRecovery.child_spec(
          name: Clay.RuntimeRecovery,
          recoveries: [{__MODULE__, :fail_recovery, []}]
        )
      )

    monitor = Process.monitor(recovery)
    assert_receive {:DOWN, ^monitor, :process, ^recovery, reason}
    refute reason == :normal
    assert Clay.RuntimeRecovery.pending?()
    assert_raise RuntimeError, "Runtime recovery failed", &Clay.RuntimeRecovery.await/0
  end

  def fail_recovery, do: raise("test recovery failure")

  def wait_for_database(caller, gate, booted_at) do
    if Agent.get(gate, & &1) do
      send(caller, {:recovered, booted_at})
    else
      send(caller, {:waiting, booted_at})
      raise DBConnection.ConnectionError, message: "database is offline"
    end
  end
end
