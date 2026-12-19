defmodule ClayGateway.BootstrapTest do
  # shared: application config session_signing_key is global
  use Clay.GatewayCase, async: false
  @moduletag area: :runner
  @moduletag :integration

  alias Clay.Sessions.{Bootstrap, Capability, Session}

  setup context do
    previous_key = Application.fetch_env(:clay, :session_signing_key)
    previous_token = System.get_env("CLAY_BOOTSTRAP_TOKEN")
    Application.put_env(:clay, :session_signing_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      case previous_key do
        {:ok, key} -> Application.put_env(:clay, :session_signing_key, key)
        :error -> Application.delete_env(:clay, :session_signing_key)
      end

      if previous_token,
        do: System.put_env("CLAY_BOOTSTRAP_TOKEN", previous_token),
        else: System.delete_env("CLAY_BOOTSTRAP_TOKEN")
    end)

    start_supervised!(Clay.Gateway.Limits)

    bootstrap_opts =
      if context[:freeze_bootstrap_clock], do: [clock: fn -> 0 end], else: []

    start_supervised!({Clay.Gateway.BootstrapAdmission, bootstrap_opts})
    start_supervised!({Task.Supervisor, name: Clay.Gateway.StreamSupervisor})
    start_supervised!(Clay.Gateway.Streams)
    start_supervised!({Clay.Gateway.Drain, name: Clay.Gateway.Drain})
    start_supervised!(ClayGateway.Endpoint)

    session = owner(fn -> Clay.RunnerFixtures.session_fixture(%{source_ip: nil}) end)
    on_exit(fn -> owner(fn -> Clay.Repo.delete!(session) end) end)
    %{session: session}
  end

  test "task environment contains only a bootstrap credential and Postgres stores only its hash",
       %{
         session: session
       } do
    assert {:error, :source_ip_unbound} = owner(fn -> Clay.Sessions.mint(session.id) end)
    before_issue = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    assert {:ok, [{"CLAY_BOOTSTRAP_TOKEN", token}]} =
             owner(fn -> Bootstrap.environment(session.id) end)

    assert byte_size(token) == 43
    assert {:error, :invalid_signature} = Capability.verify(token)

    %{rows: [[hash, expires_at, nil, nil]]} =
      owner(fn ->
        Clay.Repo.query!(
          "SELECT bootstrap_token_hash, bootstrap_expires_at, bootstrap_consumed_at, source_ip FROM sessions WHERE id = $1",
          [Ecto.UUID.dump!(session.id)]
        )
      end)

    assert hash == :crypto.hash(:sha256, token)
    after_issue = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    assert NaiveDateTime.compare(expires_at, NaiveDateTime.add(before_issue, 300)) in [:eq, :gt]
    assert NaiveDateTime.compare(expires_at, NaiveDateTime.add(after_issue, 300)) in [:eq, :lt]
    assert {:error, :bootstrap_unavailable} = owner(fn -> Bootstrap.issue(session.id) end)
  end

  test "exchange binds the real peer, rejects reuse and denies capability replay from another IP",
       %{
         session: session
       } do
    token = issue(session)

    conn =
      Plug.Test.conn(:post, "/runner/bootstrap", Jason.encode!(%{source_ip: "10.0.1.99"}))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> Plug.Conn.put_req_header("x-forwarded-for", "10.0.1.99")
      |> Map.put(:remote_ip, {10, 0, 1, 7})
      |> ClayGateway.Endpoint.call([])

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
    %{"capability" => capability, "session_id" => id} = Jason.decode!(conn.resp_body)
    assert id == session.id
    assert {:ok, claims} = Capability.verify(capability)
    bound = owner(fn -> Clay.Repo.get!(Session, id) end)
    assert bound.source_ip == "10.0.1.7"
    assert claims == Capability.claims(bound)
    assert {:ok, _} = Clay.Gateway.RunnerAuth.verify(capability, {10, 0, 1, 7})
    assert {:error, :unauthorized} = Clay.Gateway.RunnerAuth.verify(capability, {10, 0, 1, 8})
    assert {:ok, _} = owner(fn -> Clay.Sessions.verify(capability, "10.0.1.7") end)

    params = %{"capability" => capability}

    assert {:ok, _} =
             ClayGateway.RunnerSocket.connect(params, %Phoenix.Socket{}, peer({10, 0, 1, 7}))

    assert :error =
             ClayGateway.RunnerSocket.connect(params, %Phoenix.Socket{}, peer({10, 0, 1, 8}))

    assert response(token, {10, 0, 1, 7}).status == 401
    assert response(token, {10, 0, 1, 8}).status == 401
    assert {:error, :bootstrap_unavailable} = owner(fn -> Bootstrap.issue(id) end)
  end

  test "competing restricted database connections can consume a token only once", %{
    session: session,
    connection_options: options
  } do
    token = issue(session)
    hash = :crypto.hash(:sha256, token)
    supervisor = start_supervised!(Task.Supervisor)

    connections =
      for _ <- 1..2 do
        start_supervised!(Supervisor.child_spec({Postgrex, options}, id: make_ref()))
      end

    tasks =
      for {connection, ip} <- Enum.zip(connections, ["10.0.1.7", "10.0.1.8"]) do
        Task.Supervisor.async_nolink(supervisor, fn ->
          receive do
            :exchange ->
              Postgrex.query!(connection, "SELECT public.consume_bootstrap($1, $2)", [hash, ip])
          end
        end)
      end

    for task <- tasks, do: send(task.pid, :exchange)
    results = Enum.map(tasks, &Task.await(&1, to_timeout(second: 5)))
    assert Enum.count(results, &match?(%{rows: [[state]]} when is_map(state), &1)) == 1
    assert Enum.count(results, &(&1.rows == [[nil]])) == 1
    assert {:error, :unauthorized} = Bootstrap.exchange(token, "10.0.1.7")
  end

  test "signing failure rolls back consumption and IP binding", %{session: session} do
    token = issue(session)
    key = Application.fetch_env!(:clay, :session_signing_key)
    Application.delete_env(:clay, :session_signing_key)
    assert response(token).status == 503
    assert owner(fn -> Clay.Repo.get!(Session, session.id).source_ip end) == nil
    Application.put_env(:clay, :session_signing_key, key)
    assert response(token).status == 200
    assert response(token).status == 401
  end

  test "expiry, expired leases and revocation reject exchange", %{session: session} do
    token = issue(session)

    for sql <- [
          "UPDATE sessions SET bootstrap_expires_at = date_trunc('second', clock_timestamp() AT TIME ZONE 'UTC') WHERE id = $1",
          "UPDATE sessions SET bootstrap_expires_at = lease_expires_at, state = 'inactive' WHERE id = $1",
          "UPDATE sessions SET state = 'active', lease_expires_at = date_trunc('second', clock_timestamp() AT TIME ZONE 'UTC') WHERE id = $1"
        ] do
      owner(fn -> Clay.Repo.query!(sql, [Ecto.UUID.dump!(session.id)]) end)
      assert response(token).status == 401
    end
  end

  test "bootstrap lifetime cannot extend the session lease", %{session: session} do
    lease = DateTime.utc_now() |> DateTime.add(30) |> DateTime.truncate(:second)

    owner(fn ->
      session |> Ecto.Changeset.change(lease_expires_at: lease) |> Clay.Repo.update!()
    end)

    _token = issue(session)

    assert %{rows: [[true]]} =
             owner(fn ->
               Clay.Repo.query!(
                 "SELECT bootstrap_expires_at = lease_expires_at FROM sessions WHERE id = $1",
                 [Ecto.UUID.dump!(session.id)]
               )
             end)
  end

  test "malformed credentials and unknown tokens fail without consuming a valid token", %{
    session: session
  } do
    token = issue(session)

    for invalid <- [
          "",
          "bad",
          String.duplicate("!", 43),
          String.duplicate("a", 8193),
          Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        ] do
      assert response(invalid).status == 401
    end

    assert {:error, :unauthorized} = Bootstrap.exchange(token, "bad-peer")

    assert Plug.Test.conn(:post, "/runner/bootstrap")
           |> ClayGateway.Endpoint.call([])
           |> Map.fetch!(:status) == 401

    assert Plug.Test.conn(:get, "/runner/bootstrap")
           |> ClayGateway.Endpoint.call([])
           |> Map.fetch!(:status) == 405

    assert response(token).status == 200
  end

  test "drain rejects exchange before consuming the token", %{session: session} do
    token = issue(session)
    assert :ok = Clay.Gateway.Streams.drain()
    assert response(token).status == 503
    assert {:ok, _} = Bootstrap.exchange(token, "127.0.0.1")
  end

  @tag :tmp_dir
  test "worker exchanges its environment token over verified TLS through the real endpoint", %{
    session: session,
    tmp_dir: tmp
  } do
    {port, ca} = tls_gateway(tmp)
    url = "https://localhost:#{port}/runner/bootstrap"
    token = issue(session)
    System.put_env("CLAY_BOOTSTRAP_TOKEN", token)

    assert {:error, :bootstrap_unavailable} = Clay.Runner.Bootstrap.exchange(url)
    assert System.get_env("CLAY_BOOTSTRAP_TOKEN") == nil
    System.put_env("CLAY_BOOTSTRAP_TOKEN", token)

    assert {:ok, %{"capability" => capability, "session_id" => id}} =
             Clay.Runner.Bootstrap.exchange(url, transport_opts: [cacertfile: ca])

    assert id == session.id
    assert System.get_env("CLAY_BOOTSTRAP_TOKEN") == nil
    assert {:ok, _} = Clay.Gateway.RunnerAuth.verify(capability, {127, 0, 0, 1})

    client =
      start_supervised!(
        {Clay.Runner.Client,
         url: "wss://localhost:#{port}/runner/websocket",
         capability: capability,
         session_id: id,
         outbox_path: Path.join(tmp, "outbox.json"),
         owner: self(),
         transport_opts: [cacertfile: ca]}
      )

    assert_receive {:runner_ready, ^client, _}, to_timeout(second: 5)
    assert {:ok, 1} = Clay.Runner.Client.emit(client, "turn_completed", %{})
    assert_receive {:runner_event_ack, ^client, 1}, to_timeout(second: 5)

    assert {:ok, [%{"seq" => 1, "kind" => "turn_completed"}]} =
             owner(fn -> Clay.Runner.events(id) end)

    System.put_env("CLAY_BOOTSTRAP_TOKEN", token)

    assert {:error, :bootstrap_unavailable} =
             Clay.Runner.Bootstrap.exchange(url, transport_opts: [cacertfile: ca])

    assert System.get_env("CLAY_BOOTSTRAP_TOKEN") == nil
  end

  @tag :tmp_dir
  test "a worker retries a token its session doesn't hold yet, and a consumed one stays refused",
       %{session: session, tmp_dir: tmp} do
    {port, ca} = tls_gateway(tmp)
    url = "https://localhost:#{port}/runner/bootstrap"
    token = unknown_token()
    queries = observe_queries()
    System.put_env("CLAY_BOOTSTRAP_TOKEN", token)

    exchange =
      Task.async(fn ->
        Clay.Runner.Bootstrap.exchange(url,
          transport_opts: [cacertfile: ca],
          attempts: 5,
          interval: 200
        )
      end)

    # The first try meets no session; then the launcher opens it with this token.
    assert_receive {^queries, "SELECT public.consume_bootstrap" <> _}, to_timeout(second: 5)

    owner(fn ->
      Clay.Repo.query!(
        "UPDATE sessions SET bootstrap_token_hash = $2, bootstrap_expires_at = lease_expires_at WHERE id = $1",
        [Ecto.UUID.dump!(session.id), :crypto.hash(:sha256, token)]
      )
    end)

    assert {:ok, %{"session_id" => id}} = Task.await(exchange, to_timeout(second: 10))
    assert id == session.id

    System.put_env("CLAY_BOOTSTRAP_TOKEN", token)

    assert {:error, :bootstrap_unavailable} =
             Clay.Runner.Bootstrap.exchange(url,
               transport_opts: [cacertfile: ca],
               attempts: 2,
               interval: 50
             )
  end

  test "worker refuses cleartext exchange and removes the environment credential", %{
    session: session
  } do
    token = issue(session)
    System.put_env("CLAY_BOOTSTRAP_TOKEN", token)

    assert {:error, :bootstrap_unavailable} =
             Clay.Runner.Bootstrap.exchange("http://localhost/runner/bootstrap")

    assert System.get_env("CLAY_BOOTSTRAP_TOKEN") == nil
    assert response(token).status == 200
  end

  @tag freeze_bootstrap_clock: true
  test "unknown token floods share a peer budget and stop before any further database work" do
    queries = observe_queries()

    for _ <- 1..12, do: assert(response(unknown_token()).status == 401)
    assert consume_count(drain_queries(queries)) == 12

    for number <- 1..500 do
      conn =
        Plug.Test.conn(:post, "/runner/bootstrap")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> unknown_token())
        |> Plug.Conn.put_req_header("x-forwarded-for", "10.0.1.#{rem(number, 256)}")
        |> ClayGateway.Endpoint.call([])

      assert conn.status == 429
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
    end

    refute_received {^queries, _}
    assert response(unknown_token(), {10, 0, 1, 7}).status == 401
    assert consume_count(drain_queries(queries)) == 1
  end

  @tag freeze_bootstrap_clock: true
  test "consumed token floods are throttled before starting further transactions", %{
    session: session
  } do
    token = issue(session)
    queries = observe_queries()
    assert response(token).status == 200
    for _ <- 1..11, do: assert(response(token).status == 401)
    assert consume_count(drain_queries(queries)) == 12
    for _ <- 1..500, do: assert(response(token).status == 429)
    refute_received {^queries, _}
  end

  @tag freeze_bootstrap_clock: true
  test "a global budget stops floods from new peers before database checkout" do
    token = unknown_token()
    queries = observe_queries()
    for number <- 1..60, do: assert(response(token, {10, 0, 1, number}).status == 401)
    assert consume_count(drain_queries(queries)) == 60
    for number <- 1..100, do: assert(response(token, {10, 0, 2, number}).status == 429)
    refute_received {^queries, _}
  end

  test "a held admission slot rejects another peer before database checkout", %{session: session} do
    token = issue(session)
    {:ok, lease} = Clay.Gateway.BootstrapAdmission.admit("10.0.1.7")
    queries = observe_queries()
    assert response(token, {10, 0, 1, 8}).status == 503
    refute_received {^queries, _}
    Clay.Gateway.BootstrapAdmission.release(lease)
    assert response(token, {10, 0, 1, 8}).status == 200
    assert consume_count(drain_queries(queries)) == 1
  end

  @tag capture_log: true
  test "a database checkout exception returns JSON 503 and releases admission", %{
    session: session
  } do
    token = issue(session)
    supervisor = start_supervised!(Task.Supervisor)
    owner = self()

    holder =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Clay.Gateway.Repo.checkout(fn ->
          send(owner, :checked_out)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :checked_out, to_timeout(second: 5)
    queries = observe_queries()
    conn = response(token)
    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => "bootstrap_unavailable"}
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
    attempts = drain_queries(queries)
    assert "begin" in attempts
    assert consume_count(attempts) == 0
    send(holder.pid, :release)
    assert :ok = Task.await(holder, to_timeout(second: 5))
    assert response(token).status == 200
  end

  @tag capture_log: true
  test "a terminated database backend at BEGIN returns JSON 503", %{session: session} do
    token = issue(session)

    conn =
      Clay.Gateway.Repo.checkout(fn ->
        %{rows: [[backend]]} = Clay.Gateway.Repo.query!("SELECT pg_backend_pid()")
        owner(fn -> Clay.Repo.query!("SELECT pg_terminate_backend($1)", [backend]) end)
        response(token)
      end)

    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => "bootstrap_unavailable"}
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
    assert owner(fn -> Clay.Repo.get!(Session, session.id).source_ip end) == nil
  end

  defp tls_gateway(tmp) do
    %{port: port, ca: ca} = Clay.TLSFixtures.gateway_listener(tmp)
    {port, ca}
  end

  defp observe_queries do
    handler = "bootstrap-queries-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:clay, :gateway, :repo, :query],
        fn _, _, metadata, {owner, handler} -> send(owner, {handler, metadata.query}) end,
        {self(), handler}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  defp drain_queries(handler, queries \\ []) do
    receive do
      {^handler, query} -> drain_queries(handler, [query | queries])
    after
      0 -> queries
    end
  end

  defp consume_count(queries), do: Enum.count(queries, &String.contains?(&1, "consume_bootstrap"))
  defp unknown_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp issue(session) do
    {:ok, token} = owner(fn -> Bootstrap.issue(session.id) end)
    token
  end

  defp response(token, ip \\ {127, 0, 0, 1}) do
    Plug.Test.conn(:post, "/runner/bootstrap")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> Map.put(:remote_ip, ip)
    |> ClayGateway.Endpoint.call([])
  end

  defp peer(ip), do: %{peer_data: %{address: ip}}
  defp owner(fun), do: Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fun)
end
