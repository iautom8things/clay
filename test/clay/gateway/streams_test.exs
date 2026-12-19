defmodule Clay.Gateway.StreamsTest do
  # shared: application config gateway_deploy_token, role, screening is global
  use Clay.GatewayCase, async: false
  @moduletag area: :runner

  alias Clay.Gateway.{Repo, Streams}
  alias Clay.Gates.FakeOpenAI

  setup context do
    previous_screening = Application.fetch_env(:clay, :screening)

    Application.put_env(:clay, :screening,
      jev: Clay.ScreeningFakes.endpoint(Clay.ScreeningFakes.jev()),
      moderation: Clay.ScreeningFakes.endpoint(Clay.ScreeningFakes.moderation())
    )

    on_exit(fn ->
      case previous_screening do
        {:ok, value} -> Application.put_env(:clay, :screening, value)
        :error -> Application.delete_env(:clay, :screening)
      end
    end)

    if context[:application_stop] do
      previous = Application.fetch_env!(:clay, :role)
      Application.put_env(:clay, :role, :gateway)

      :ok =
        :application.load(
          {:application, :gateway_stop_test,
           [
             vsn: ~c"1",
             description: ~c"Gateway stop verification",
             modules: [Clay.GatewayStopApplication],
             registered: [],
             applications: [:kernel, :stdlib],
             mod: {Clay.GatewayStopApplication, []}
           ]}
        )

      on_exit(fn ->
        ExUnit.CaptureLog.capture_log(fn ->
          if List.keymember?(Application.started_applications(), :gateway_stop_test, 0),
            do: Application.stop(:gateway_stop_test)
        end)

        :application.unload(:gateway_stop_test)
        Application.put_env(:clay, :role, previous)
      end)

      :ok = Application.start(:gateway_stop_test)
    else
      for child <- Clay.Application.children(:gateway),
          Supervisor.child_spec(child, []).id in [
            Clay.Gateway.Limits,
            Clay.Gateway.StreamSupervisor,
            Clay.Gateway.Streams,
            Clay.Gateway.Drain,
            ClayGateway.Endpoint
          ] do
        start_supervised!(child)
      end
    end

    previous_token = Application.fetch_env(:clay, :gateway_deploy_token)
    Application.put_env(:clay, :gateway_deploy_token, String.duplicate("test", 8))

    on_exit(fn ->
      case previous_token do
        {:ok, value} -> Application.put_env(:clay, :gateway_deploy_token, value)
        :error -> Application.delete_env(:clay, :gateway_deploy_token)
      end
    end)

    test = self()
    handler = "gateway-drain-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :drain, :start],
      fn _event, counts, meta, owner ->
        send(owner, {:draining, counts.streams, meta.server})
      end,
      test
    )

    metrics_handler = handler <> "-observability"

    :telemetry.attach_many(
      metrics_handler,
      [[:clay, :stage, :stop], [:clay, :provider, :usage], [:clay, :metric]],
      fn event, measurements, metadata, owner ->
        send(owner, {:observability, event, measurements, metadata})
      end,
      self()
    )

    on_exit(fn -> :telemetry.detach(metrics_handler) end)
    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  @tag :application_stop
  test "actual OTP shutdown drains an open HTTP stream and settles through the real restricted repo" do
    reservation = reservation()
    server = start_supervised!({FakeOpenAI, owner: self(), mode: :paused})

    upstream = fn ->
      response =
        Req.post!("http://127.0.0.1:#{FakeOpenAI.port(server)}/v1/responses",
          json: %{"stream" => true},
          retry: false
        )

      [terminal] =
        Regex.scan(~r/data: ([^\n]+)\n/, response.body, capture: :all_but_first)
        |> Enum.map(fn [json] -> Jason.decode!(json) end)
        |> Enum.filter(&(&1["type"] == "response.completed"))

      {:ok,
       %{
         credits: Decimal.new("0.0105"),
         provider_request_id: terminal["response"]["id"],
         usage: terminal["response"]["usage"]
       }}
    end

    assert {:ok, stream} = Streams.start_stream(reservation.session_id, reservation, upstream)
    assert_receive {:openai_paused, handler, provider}, to_timeout(second: 5)
    ref = Process.monitor(stream)
    test = self()
    tasks = start_supervised!({Task.Supervisor, name: nil})

    shutdown =
      Task.Supervisor.async_nolink(tasks, fn ->
        result = Application.stop(:gateway_stop_test)
        send(test, {:prepared_to_stop, result})
        :ok
      end)

    assert_receive {:draining, 1, _server}
    refute Streams.accepting?()
    assert {:error, :draining} = Streams.start_stream("another", reservation, upstream)

    conn =
      ClayGateway.Endpoint.call(Plug.Test.conn(:get, "/health"), ClayGateway.Endpoint.init([]))

    assert conn.status == 503
    refute_received {:prepared_to_stop, _}
    assert state(reservation).state == "reserved"

    send(handler, {:finish_openai, provider})
    assert_receive {:prepared_to_stop, :ok}, to_timeout(second: 5)
    assert :ok = Task.await(shutdown)
    assert_receive {:DOWN, ^ref, :process, ^stream, :normal}
    settled = state(reservation)
    assert settled.state == "settled"
    assert Decimal.equal?(settled.credits, "0.0105")
    assert settled.provider == provider
    assert settlement_count(reservation) == 1
    session_id = reservation.session_id

    assert_received {:observability, [:clay, :provider, :usage],
                     %{
                       ordinary_input: 40,
                       cache_read: 80,
                       cache_write: 0,
                       output: 12,
                       cost_usd: cost,
                       cache_read_share: share
                     }, %{session_id: ^session_id}}

    assert_in_delta cost, 0.00042, 0.000001
    assert_in_delta share, 2 / 3, 0.000001

    assert_received {:observability, [:clay, :metric], %{value: 132},
                     %{metric: :tpm_used, session_id: ^session_id}}

    assert_received {:observability, [:clay, :stage, :stop], _,
                     %{
                       stage: :model,
                       outcome: :ok,
                       upstream_outcome: :ok,
                       settlement_outcome: :ok,
                       session_id: ^session_id
                     }}

    assert Process.whereis(Streams) == nil
  end

  @tag :application_stop
  test "checked stop retains failed settlement work and never requests OTP shutdown" do
    reservation = reservation()
    registry = Process.whereis(Streams)

    assert {:ok, _} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               {:ok, %{credits: Decimal.new(100), provider_request_id: "failed-provider"}}
             end)

    assert {:error, :settlement_failed} = Streams.stop(:gateway_stop_test)
    assert Process.whereis(Streams) == registry
    assert List.keymember?(Application.started_applications(), :gateway_stop_test, 0)
    refute Streams.accepting?()
    assert state(reservation).state == "reserved"

    assert [
             %{
               reservation: ^reservation,
               outcome: {:error, {:settlement_failed, settlement}}
             }
           ] = Streams.unsettled()

    assert Decimal.equal?(settlement.credits, 100)
    assert settlement.provider_request_id == "failed-provider"
    assert deploy_request("drain").status == 409
    assert deploy_request("resume").status == 409
    refute Streams.accepting?()

    ref = Process.monitor(registry)

    assert ExUnit.CaptureLog.capture_log(fn ->
             assert :ok = Application.stop(:gateway_stop_test)
           end) =~ "Gateway stopped without successful drain"

    assert_receive {:DOWN, ^ref, :process, ^registry, :shutdown}
    assert state(reservation).state == "reserved"
  end

  @tag :application_stop
  test "a supervised registry crash keeps admission closed while existing owners settle" do
    reservation = reservation()
    test = self()

    assert {:ok, stream} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               send(test, {:stream_open, self()})

               receive do
                 :terminal -> {:error, :no_usage}
               end
             end)

    assert_receive {:stream_open, upstream}
    registry = Process.whereis(Streams)
    {:links, links} = Process.info(registry, :links)
    [supervisor] = links
    ref = Process.monitor(registry)
    stream_ref = Process.monitor(stream)
    Process.exit(registry, :kill)
    assert_receive {:DOWN, ^ref, :process, ^registry, :killed}
    assert {:error, :not_found} = Supervisor.restart_child(supervisor, Streams)
    refute Streams.accepting?()

    assert {:error, :recovery_required} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               flunk("duplicate")
             end)

    assert {:error, :recovery_required} = Streams.stop(:gateway_stop_test)
    assert state(reservation).state == "reserved"
    refute_received {:DOWN, ^stream_ref, :process, ^stream, _}
    send(upstream, :terminal)
    assert_receive {:DOWN, ^stream_ref, :process, ^stream, :normal}, to_timeout(second: 5)
    assert state(reservation).state == "settled"
    assert settlement_count(reservation) == 1
    assert {:error, :recovery_required} = Streams.drain()
  end

  test "only authenticated loopback peers can request the explicit deployment drain" do
    external =
      Plug.Test.conn(:post, "/internal/drain")
      |> Plug.Conn.put_req_header(
        "authorization",
        "Bearer " <> Application.fetch_env!(:clay, :gateway_deploy_token)
      )

    external = %{external | remote_ip: {10, 0, 0, 1}}
    conn = ClayGateway.Endpoint.call(external, [])
    assert conn.status == 404
    assert ClayGateway.Endpoint.call(Plug.Test.conn(:post, "/internal/drain"), []).status == 404
    assert Streams.accepting?()
    conn = deploy_request("drain")
    assert conn.status == 200
    refute Streams.accepting?()
    assert deploy_request("drain").status == 200
    assert deploy_request("resume").status == 200
    assert Streams.accepting?()
  end

  test "authenticated deploy waits for both stream owners and legacy deployment leases" do
    reservation = reservation()
    test = self()
    tasks = start_supervised!({Task.Supervisor, name: nil})
    assert {:ok, lease} = Clay.Gateway.Drain.open()

    assert {:ok, stream} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               send(test, {:stream_open, self()})

               receive do
                 :terminal -> {:error, :no_usage}
               end
             end)

    assert_receive {:stream_open, upstream}
    stream_ref = Process.monitor(stream)
    drain = Task.Supervisor.async_nolink(tasks, fn -> deploy_request("drain") end)
    assert_receive {:draining, 1, _}
    refute Streams.accepting?()
    assert state(reservation).state == "reserved"
    assert deploy_request("resume").status == 409
    refute Streams.accepting?()
    drain_ref = drain.ref
    refute_received {^drain_ref, _}
    send(upstream, :terminal)
    assert_receive {:DOWN, ^stream_ref, :process, ^stream, :normal}, to_timeout(second: 5)
    assert state(reservation).state == "settled"
    refute_received {^drain_ref, _}
    assert :ok = Clay.Gateway.Drain.settled(lease)
    assert %{status: 200} = Task.await(drain)
    assert settlement_count(reservation) == 1
    assert deploy_request("resume").status == 200
    assert Streams.accepting?()
  end

  @tag :application_stop
  test "a deployment tracker crash also requires recovery before admission or stop" do
    assert {:ok, _lease} = Clay.Gateway.Drain.open()
    registry = Process.whereis(Clay.Gateway.Drain)
    {:links, [supervisor]} = Process.info(registry, :links)
    ref = Process.monitor(registry)
    Process.exit(registry, :kill)
    assert_receive {:DOWN, ^ref, :process, ^registry, :killed}
    assert {:error, :not_found} = Supervisor.restart_child(supervisor, Clay.Gateway.Drain)
    refute Streams.accepting?()
    assert {:error, :recovery_required} = Streams.stop(:gateway_stop_test)
    assert deploy_request("resume").status == 409
    refute Streams.accepting?()
  end

  test "disconnecting the caller does not cancel its stream or allow another stream on the capability" do
    reservation = reservation()
    test = self()

    caller =
      Task.Supervisor.async_nolink(Clay.Gateway.StreamSupervisor, fn ->
        Streams.start_stream(reservation.session_id, reservation, fn ->
          send(test, {:stream_open, self()})

          receive do
            :terminal ->
              {:ok,
               %{credits: Decimal.new(1), provider_request_id: "disconnect-#{reservation.id}"}}
          end
        end)
      end)

    assert {:ok, stream} = Task.await(caller)
    assert_receive {:stream_open, upstream}
    ref = Process.monitor(stream)

    assert {:error, :request_in_flight} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               flunk("must not run")
             end)

    assert_received {:observability, [:clay, :metric], %{value: 1},
                     %{metric: :gateway_rejections, reason: :request_in_flight}}

    send(upstream, :terminal)
    assert :ok = Streams.drain()
    assert_receive {:DOWN, ^ref, :process, ^stream, :normal}
    assert state(reservation).state == "settled"
    assert settlement_count(reservation) == 1
  end

  test "a missing terminal result settles the full reservation before drain completes" do
    reservation = reservation()

    assert {:ok, _} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               {:error, :disconnected_upstream}
             end)

    assert :ok = Streams.drain()
    assert %{state: "settled", provider: nil} = settled = state(reservation)
    assert Decimal.equal?(settled.credits, reservation.credits)
    assert settlement_count(reservation) == 1
    session_id = reservation.session_id

    assert_received {:observability, [:clay, :stage, :stop], _,
                     %{
                       stage: :model,
                       outcome: :error,
                       upstream_outcome: :error,
                       settlement_outcome: :ok,
                       session_id: ^session_id
                     }}

    refute_received {:observability, [:clay, :provider, :usage], _, _}
  end

  test "malformed provider usage does not mask a successful upstream or fabricate TPM" do
    reservation = reservation()
    provider_id = "malformed-usage-#{Ecto.UUID.generate()}"

    assert {:ok, _} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               {:ok,
                %{
                  credits: Decimal.new(1),
                  provider_request_id: provider_id,
                  usage: %{
                    "input_tokens" => 10,
                    "output_tokens" => 2,
                    "input_tokens_details" => "invalid private provider field"
                  }
                }}
             end)

    assert :ok = Streams.drain()
    assert state(reservation).state == "settled"
    session_id = reservation.session_id

    assert_received {:observability, [:clay, :stage, :stop], _,
                     %{upstream_outcome: :ok, settlement_outcome: :ok, session_id: ^session_id}}

    assert_received {:observability, [:clay, :provider, :usage],
                     %{ordinary_input: nil, output: nil, cost_usd: 0.04},
                     %{session_id: ^session_id}}

    refute_received {:observability, [:clay, :metric], _, %{metric: :tpm_used}}
  end

  test "oversized provider input, cached and output counts cannot prevent settlement" do
    enormous = Integer.pow(10, 1000)

    for usage <- [
          %{
            "input_tokens" => enormous,
            "output_tokens" => 2,
            "input_tokens_details" => %{"cached_tokens" => 0}
          },
          %{
            "input_tokens" => 10,
            "output_tokens" => enormous,
            "input_tokens_details" => %{"cached_tokens" => 0}
          },
          %{
            "input_tokens" => 10,
            "output_tokens" => 2,
            "input_tokens_details" => %{"cached_tokens" => enormous}
          }
        ] do
      reservation = reservation()

      assert {:ok, stream} =
               Streams.start_stream(reservation.session_id, reservation, fn ->
                 {:ok,
                  %{
                    credits: Decimal.new(1),
                    provider_request_id: "oversized-#{reservation.id}",
                    usage: usage
                  }}
               end)

      ref = Process.monitor(stream)
      assert_receive {:DOWN, ^ref, :process, ^stream, :normal}, to_timeout(second: 5)
      assert state(reservation).state == "settled"
      session_id = reservation.session_id

      assert_received {:observability, [:clay, :provider, :usage],
                       %{ordinary_input: nil, output: nil, cache_read_share: nil, cost_usd: 0.04},
                       %{session_id: ^session_id}}

      assert_received {:observability, [:clay, :stage, :stop], _,
                       %{upstream_outcome: :ok, settlement_outcome: :ok, session_id: ^session_id}}

      refute_received {:observability, [:clay, :metric], _, %{metric: :tpm_used}}
    end

    assert :ok = Streams.drain()
  end

  test "drain waits for every open stream" do
    test = self()
    reservations = [reservation(), reservation()]

    for reservation <- reservations do
      assert {:ok, _} =
               Streams.start_stream(reservation.session_id, reservation, fn ->
                 send(test, {:stream_open, self()})

                 receive do
                   :terminal -> {:error, :no_usage}
                 end
               end)
    end

    assert_receive {:stream_open, first}
    assert_receive {:stream_open, second}
    drain = Task.Supervisor.async_nolink(Clay.Gateway.StreamSupervisor, fn -> Streams.drain() end)
    assert_receive {:draining, 2, _}
    first_ref = Process.monitor(first)
    send(first, :terminal)
    assert_receive {:DOWN, ^first_ref, :process, ^first, :normal}
    drain_ref = drain.ref
    refute_received {^drain_ref, _}
    send(second, :terminal)
    assert :ok = Task.await(drain)

    for reservation <- reservations do
      assert state(reservation).state == "settled"
      assert settlement_count(reservation) == 1
    end
  end

  test "a timed out upstream is stopped and its full hold settles before restart" do
    stop_supervised!(Streams)
    start_supervised!({Streams, timeout: 0})
    reservation = reservation()

    assert {:ok, _} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               receive do
                 :never -> :ok
               end
             end)

    assert :ok = Streams.drain()
    assert state(reservation).state == "settled"
    assert Decimal.equal?(state(reservation).credits, reservation.credits)
    session_id = reservation.session_id

    assert_received {:observability, [:clay, :stage, :stop], _,
                     %{
                       stage: :model,
                       outcome: :timeout,
                       upstream_outcome: :timeout,
                       settlement_outcome: :ok,
                       session_id: ^session_id
                     }}

    refute_received {:observability, [:clay, :provider, :usage], _, _}
  end

  test "a cut stream with a bound settles what it can have generated since it was sent, not its hold" do
    bound = %{input_tokens: 4_000, max_output_tokens: 32_000}
    reservation = Map.put(reservation(), :cut_bound, bound)
    test = self()
    started = System.monotonic_time(:millisecond)

    assert {:ok, stream} =
             Streams.start_stream(reservation.session_id, reservation, fn owner ->
               send(owner, {:gateway_provider, self(), "cut-#{reservation.id}"})
               send(test, {:upstream, self()})

               receive do
                 :never -> :ok
               end
             end)

    assert_receive {:upstream, upstream}
    ref = Process.monitor(upstream)
    # sleep-ok: measures elapsed time for the cut-stream billing bound
    Process.sleep(200)
    Clay.Gateway.Stream.cancel(stream)
    assert_receive {:DOWN, ^ref, :process, ^upstream, :killed}
    elapsed = System.monotonic_time(:millisecond) - started
    assert :ok = Streams.drain()

    assert %{state: "settled", credits: credits, provider: provider} = state(reservation)
    assert provider == "cut-#{reservation.id}"
    assert Decimal.compare(credits, Clay.Gateway.Tokens.cut_credits(4_000, 32_000, 200)) != :lt

    assert Decimal.compare(credits, Clay.Gateway.Tokens.cut_credits(4_000, 32_000, elapsed)) !=
             :gt

    assert Decimal.compare(credits, Clay.Gateway.Tokens.credits(4_000, 32_000)) == :lt
    assert settlement_count(reservation) == 1
  end

  test "a cancelled stream without a bound kills its upstream and settles the full hold with the known provider ID" do
    reservation = reservation()
    test = self()

    assert {:ok, stream} =
             Streams.start_stream(reservation.session_id, reservation, fn owner ->
               send(owner, {:gateway_provider, self(), "cut-#{reservation.id}"})
               send(test, {:upstream, self()})

               receive do
                 :never -> :ok
               end
             end)

    assert_receive {:upstream, upstream}
    ref = Process.monitor(upstream)
    Clay.Gateway.Stream.cancel(stream)
    assert_receive {:DOWN, ^ref, :process, ^upstream, :killed}
    assert :ok = Streams.drain()

    assert %{state: "settled", provider: provider} = settled = state(reservation)
    assert provider == "cut-#{reservation.id}"
    assert Decimal.equal?(settled.credits, reservation.credits)
    assert settlement_count(reservation) == 1
    session_id = reservation.session_id

    assert_received {:observability, [:clay, :stage, :stop], _,
                     %{
                       stage: :model,
                       outcome: :cancelled,
                       upstream_outcome: :cancelled,
                       settlement_outcome: :ok,
                       session_id: ^session_id
                     }}
  end

  test "a cancel the owner reads before the terminal reply already in its mailbox settles the reply's usage" do
    reservation = reservation()
    test = self()

    assert {:ok, stream} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               send(test, {:upstream, self()})

               receive do
                 :terminal ->
                   {:ok,
                    %{credits: Decimal.new(1), provider_request_id: "late-#{reservation.id}"}}
               end
             end)

    assert_receive {:upstream, upstream}
    ref = Process.monitor(upstream)

    # The owner sees the cancel first, with the reply queued behind it. Only a
    # suspended owner can't act on the cancel before the reply is sent.
    true = :erlang.suspend_process(stream)
    Clay.Gateway.Stream.cancel(stream)
    send(upstream, :terminal)
    assert_receive {:DOWN, ^ref, :process, ^upstream, :normal}
    true = :erlang.resume_process(stream)
    assert :ok = Streams.drain()

    assert %{state: "settled", credits: credits} = state(reservation)
    assert Decimal.equal?(credits, 1)
    assert settlement_count(reservation) == 1
  end

  test "a cancel before the upstream starts forwards nothing and settles zero" do
    reservation = reservation()
    test = self()
    Clay.Gateway.Stream.cancel(self())

    assert :ok =
             Clay.Gateway.Stream.run(
               reservation,
               fn -> send(test, :forwarded) end,
               Clay.Gateway.StreamSupervisor,
               to_timeout(second: 5)
             )

    refute_received :forwarded
    assert %{state: "settled", credits: credits, provider: nil} = state(reservation)
    assert Decimal.equal?(credits, 0)
    assert settlement_count(reservation) == 1
  end

  test "the manager refuses a body budget that cannot hold one full body beside the reserve" do
    # Three quarters of 10 MiB is under the 8 MiB cap; of 11 MiB, over it.
    too_small = 10 * 1_048_576

    assert {:error, {:body_budget_below_cap, ^too_small}} =
             GenServer.start(Streams, max_body_bytes: too_small)

    assert {:ok, pid} = GenServer.start(Streams, max_body_bytes: 11 * 1_048_576)
    GenServer.stop(pid)
  end

  # Past it, admit's call would give up while the body still waits in the queue.
  test "the manager refuses a body wait longer than admit's call allows for" do
    assert {:error, {:body_wait_above, wait}} =
             GenServer.start(Streams, body_wait: to_timeout(second: 11))

    assert {:ok, pid} = GenServer.start(Streams, body_wait: wait)
    GenServer.stop(pid)
  end

  test "settlement failures fail the drain instead of reporting a safe restart" do
    reservation = reservation()

    assert {:ok, _} =
             Streams.start_stream(reservation.session_id, reservation, fn ->
               {:ok,
                %{credits: Decimal.new(100), provider_request_id: "invalid-#{reservation.id}"}}
             end)

    assert {:error, :settlement_failed} = Streams.drain()
    session_id = reservation.session_id

    assert_received {:observability, [:clay, :stage, :stop], _,
                     %{
                       outcome: :error,
                       upstream_outcome: :ok,
                       settlement_outcome: :error,
                       session_id: ^session_id
                     }}

    assert state(reservation).state == "reserved"
    assert {:error, :settlement_failed} = Streams.drain()
    stop_supervised!(Streams)
    start_supervised!(Streams)
    refute Streams.accepting?()
    assert {:error, :settlement_failed} = Streams.drain()
    assert {:error, :settlement_failed} = Streams.resume()
  end

  defp reservation do
    tenant = Ecto.UUID.generate()
    session = Ecto.UUID.generate()
    id = Ecto.UUID.generate()

    owner(fn ->
      # Seed a tenant without a login identity; registration always adds an unrelated user.
      Clay.Repo.insert!(%Clay.Accounts.Tenant{id: tenant})
      now = DateTime.utc_now()

      assert {:ok, _} =
               Clay.Usage.configure_account(
                 tenant,
                 :pro,
                 DateTime.add(now, -60),
                 DateTime.shift(now, month: 1)
               )

      assert {:ok, _} =
               Clay.Usage.grant(
                 tenant,
                 :allowance,
                 750,
                 "gateway-fixture",
                 DateTime.add(now, -60),
                 DateTime.shift(now, month: 1)
               )
    end)

    on_exit(fn ->
      owner(fn ->
        encoded = Ecto.UUID.dump!(tenant)
        Clay.Repo.query!("DELETE FROM ledger_entries WHERE tenant_id = $1", [encoded])

        Clay.Repo.query!(
          "DELETE FROM usage_allocations WHERE reservation_id IN (SELECT id FROM usage_reservations WHERE tenant_id = $1)",
          [encoded]
        )

        for table <- ~w(usage_reservations usage_sessions usage_grants usage_accounts),
            do: Clay.Repo.query!("DELETE FROM #{table} WHERE tenant_id = $1", [encoded])

        Clay.Repo.query!("DELETE FROM tenants WHERE id = $1", [encoded])
      end)
    end)

    assert {:ok, %{rows: [[%{"state" => "reserved"}]]}} =
             Repo.query(
               "SELECT public.reserve($1::uuid, $2::uuid, $3::uuid, 10::numeric, 0::bigint, false)",
               [Ecto.UUID.dump!(tenant), Ecto.UUID.dump!(session), Ecto.UUID.dump!(id)]
             )

    %{tenant_id: tenant, session_id: session, id: id, credits: Decimal.new(10)}
  end

  defp state(reservation) do
    owner(fn ->
      %{rows: [[state, credits, provider]]} =
        Clay.Repo.query!(
          "SELECT state, actual_credits, provider_request_id FROM usage_reservations WHERE id = $1",
          [Ecto.UUID.dump!(reservation.id)]
        )

      %{state: state, credits: credits, provider: provider}
    end)
  end

  defp settlement_count(reservation) do
    owner(fn ->
      %{rows: [[count]]} =
        Clay.Repo.query!(
          "SELECT count(*) FROM ledger_entries WHERE reservation_id = $1 AND kind = 'settle'",
          [Ecto.UUID.dump!(reservation.id)]
        )

      count
    end)
  end

  defp owner(fun), do: Ecto.Adapters.SQL.Sandbox.unboxed_run(Clay.Repo, fun)

  defp deploy_request(action) do
    Plug.Test.conn(:post, "/internal/#{action}")
    |> Plug.Conn.put_req_header(
      "authorization",
      "Bearer " <> Application.fetch_env!(:clay, :gateway_deploy_token)
    )
    |> ClayGateway.Endpoint.call([])
  end

  test "an unknown admission lease is expired" do
    assert {:error, :admission_expired} =
             Streams.submit(
               make_ref(),
               %{},
               %{credits: Decimal.new(1), input_tokens: 1, bytes: 2},
               Streams
             )
  end
end
