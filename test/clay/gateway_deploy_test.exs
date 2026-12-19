defmodule Clay.Gateway.DeployTest do
  # shared: application config gateway_deploy_token is global
  use Clay.TestCase, async: false
  @moduletag area: :runner
  alias Clay.Gateway.{Deploy, Drain}
  import Plug.Conn

  setup do
    start_supervised!({Drain, name: Drain})
    start_supervised!(Clay.Gateway.Limits)
    start_supervised!({Task.Supervisor, name: Clay.Gateway.StreamSupervisor})
    start_supervised!(Clay.Gateway.Streams)
    start_supervised!(ClayGateway.Endpoint)
    previous = Application.get_env(:clay, :gateway_deploy_token)
    token = String.duplicate("test", 8)
    Application.put_env(:clay, :gateway_deploy_token, token)
    on_exit(fn -> Application.put_env(:clay, :gateway_deploy_token, previous) end)
    %{token: token}
  end

  test "loopback bearer token can drain and resume through the gateway endpoint", %{token: token} do
    for action <- ~w(drain resume) do
      conn = Plug.Test.conn(:post, "/internal/#{action}")
      conn = %{conn | remote_ip: {127, 0, 0, 1}}

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> ClayGateway.Endpoint.call([])

      assert conn.status == 200
      assert Clay.Gateway.Streams.accepting?() == (action == "resume")
    end
  end

  test "workers and requests without the deploy secret cannot drain", %{token: token} do
    for {ip, supplied} <- [{{10, 43, 0, 2}, token}, {{127, 0, 0, 1}, "wrong"}] do
      for {method, path} <- [
            {:post, "/internal/drain"},
            {:get, "/internal/provider"},
            {:post, "/internal/provider/fallback"},
            {:post, "/internal/provider/openai"}
          ] do
        conn =
          Plug.Test.conn(method, path)
          |> put_req_header("authorization", "Bearer " <> supplied)

        conn = Deploy.call(%{conn | remote_ip: ip}, [])
        assert conn.status == 404
        assert %{draining: false} = Drain.status()
      end
    end
  end
end
