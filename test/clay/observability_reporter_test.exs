defmodule Clay.Observability.ReporterTest do
  # shared: the application Reporter child is stopped and restarted
  use Clay.TestCase, async: false
  @moduletag area: :runner
  alias Clay.Observability
  alias Clay.Observability.{CloudWatch, Metrics, Reporter, TestCloudWatchClient, TestSink}

  setup do
    :ok = Supervisor.terminate_child(Clay.Supervisor, Reporter)
    on_exit(fn -> Supervisor.restart_child(Clay.Supervisor, Reporter) end)
    :ok
  end

  test "CloudWatch is off without explicit enablement and an injected client" do
    assert :ok = CloudWatch.emit_batch([], client: {TestCloudWatchClient, owner: self()})
    refute_received {:put_metric_data, _}

    assert {:error, :invalid_config} =
             CloudWatch.emit_batch([], enabled: true, environment: "production")

    assert {:error, :invalid_config} =
             CloudWatch.emit_batch([],
               enabled: true,
               environment: "arbitrary",
               client: {TestCloudWatchClient, owner: self()}
             )

    refute_received {:put_metric_data, _}
  end

  test "fit claim limit breaches go to the security namespace only" do
    start_supervised!(
      {Reporter,
       sinks: [
         {CloudWatch,
          enabled: true, environment: "production", client: {TestCloudWatchClient, owner: self()}}
       ]}
    )

    :telemetry.execute([:clay, :fit_claims, :limit_breach], %{count: 1}, %{tenant_id: "private"})
    Observability.record(:web_5xx, 1)
    assert :ok = Reporter.flush()

    assert_receive {:put_metric_data, %{"Namespace" => "Clay/Operations", "MetricData" => ops}}
    refute Enum.any?(ops, &(&1["MetricName"] == "FitCreditClaimLimitBreaches"))

    assert_receive {:put_metric_data,
                    %{
                      "Namespace" => "Clay/Security",
                      "MetricData" => [%{"MetricName" => "FitCreditClaimLimitBreaches"} = breach]
                    }}

    assert breach["Value"] == 1
    refute inspect(breach) =~ "private"
  end

  test "reporter exports interval counters, latest gauges, raw latency values and alarm rollups offline" do
    start_supervised!(
      {Reporter,
       sinks: [
         {CloudWatch,
          enabled: true, environment: "production", client: {TestCloudWatchClient, owner: self()}}
       ]}
    )

    for definition <- Metrics.definitions() do
      for value <- [10, 20, 10] do
        Observability.record(definition.id, value, %{
          reason: :unauthorized,
          action: :expired,
          tenant_id: Ecto.UUID.generate(),
          url: "private"
        })
      end
    end

    Observability.record(:gateway_rejections, 7, %{reason: "private unbounded string"})
    :telemetry.execute([:clay, :usage, :breaker, :page], %{count: 2}, %{})
    assert :ok = Reporter.flush()
    assert_receive {:put_metric_data, %{"Namespace" => "Clay/Operations", "MetricData" => data}}

    assert_receive {:put_metric_data,
                    %{"Namespace" => "Clay/Security", "MetricData" => [security]}}

    assert Enum.sort(Enum.uniq(Enum.map(data, & &1["MetricName"]))) ==
             Enum.sort(["UsageBreakerTrips" | Enum.map(Metrics.definitions(), & &1.name)])

    environment = %{"Name" => "Environment", "Value" => "production"}

    for datum <- data do
      assert environment in datum["Dimensions"]
      assert Enum.all?(datum["Dimensions"], &(&1["Name"] in ["Environment", "Reason", "Action"]))
      refute inspect(datum) =~ "private"
    end

    by_name = fn name -> Enum.filter(data, &(&1["MetricName"] == name)) end
    assert [%{"Value" => 10, "Unit" => "Seconds"}] = by_name.("QueueAge")
    assert [%{"Value" => 10, "Unit" => "None"}] = by_name.("SandboxMinutes")
    assert [%{"Value" => 10, "Unit" => "None"}] = by_name.("LedgerSpendRate")

    for name <- ["TaskStartLatency", "ImagePullTime"] do
      assert [%{"Values" => [10, 20], "Counts" => [2, 1], "Unit" => "Milliseconds"}] =
               by_name.(name)
    end

    for name <- ["TPMUsed", "FailedPromotions", "Web5xx"] do
      assert [%{"Value" => 40, "Unit" => "Count"}] = by_name.(name)
    end

    assert security["Value"] == 47
    assert security["Dimensions"] == [environment]

    assert Enum.any?(
             by_name.("GatewayRejections"),
             &(&1["Dimensions"] == [environment] and &1["Value"] == 47)
           )

    assert %{"Name" => "Reason", "Value" => "other"} in Enum.find(
             by_name.("GatewayRejections"),
             &(&1["Value"] == 7)
           )["Dimensions"]

    assert Enum.any?(
             by_name.("ReaperActions"),
             &(&1["Dimensions"] == [environment] and &1["Value"] == 40)
           )

    assert :ok = Reporter.flush()
    refute_received {:put_metric_data, _}
  end

  test "reporter forwards the template router's counters without the template or text" do
    start_supervised!(
      {Reporter,
       sinks: [
         {CloudWatch,
          enabled: true, environment: "production", client: {TestCloudWatchClient, owner: self()}}
       ]}
    )

    route = [:clay, :template_router, :route]
    :telemetry.execute(route, %{duration: 1, score: 0.9}, %{outcome: :template, template: "hook"})
    :telemetry.execute(route, %{duration: 1, score: 0.2}, %{outcome: :agent, template: nil})
    Clay.TemplateRouter.answered(:used, "hook")
    Clay.TemplateRouter.answered(:used, "hook")
    Clay.TemplateRouter.answered(:declined, "hook")
    assert :ok = Reporter.flush()
    assert_receive {:put_metric_data, %{"Namespace" => "Clay/Operations", "MetricData" => data}}

    assert Map.new(data, &{&1["MetricName"], &1["Value"]}) == %{
             "TemplateRoutes" => 2,
             "TemplateOffers" => 1,
             "TemplateOffersUsed" => 2,
             "TemplateOffersDeclined" => 1
           }

    refute inspect(data) =~ "hook"
  end

  test "reporter publishes through the production signed transport without network access" do
    Req.Test.set_req_test_to_shared()
    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      assert [signature] = Plug.Conn.get_req_header(conn, "authorization")
      assert signature =~ "/us-east-1/monitoring/aws4_request"
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(body)
      assert form["Action"] == "PutMetricData"
      send(owner, {:cloud_watch_request, form})
      Plug.Conn.send_resp(conn, 200, "<PutMetricDataResponse/>")
    end)

    client =
      {CloudWatch.ReqClient,
       region: "us-east-1",
       credentials: [access_key_id: "test-access", secret_access_key: "test-secret"],
       request_options: [plug: {Req.Test, __MODULE__}]}

    start_supervised!(
      {Reporter, sinks: [{CloudWatch, enabled: true, environment: "production", client: client}]}
    )

    Observability.record(:gateway_rejections, 1, %{reason: :unauthorized})
    Reporter.flush()
    assert_receive {:cloud_watch_request, %{"Namespace" => "Clay/Operations"} = operations}
    assert_receive {:cloud_watch_request, %{"Namespace" => "Clay/Security"} = security}
    assert operations["MetricData.member.1.MetricName"] == "GatewayRejections"
    assert operations["MetricData.member.1.Dimensions.member.2.Value"] == "unauthorized"
    assert security["MetricData.member.1.Dimensions.member.1.Value"] == "production"
    assert security["MetricData.member.1.Value"] == "1"

    assert :ok =
             CloudWatch.emit_batch([],
               enabled: false,
               client:
                 {CloudWatch.ReqClient,
                  credentials: fn -> flunk("disabled sink resolved credentials") end}
             )
  end

  test "a stalled sink cannot grow the mailbox, block aggregation or delay another sink" do
    reporter =
      start_supervised!(
        {Reporter,
         capacity: 64,
         drain_interval: to_timeout(hour: 1),
         export_interval: to_timeout(hour: 1),
         sink_timeout: to_timeout(millisecond: 500),
         sinks: [{TestSink, owner: self(), block: true}, {TestSink, owner: self()}]}
      )

    Observability.record(:gateway_rejections, 1, %{reason: :unauthorized})
    Reporter.flush()
    assert_receive {:sink_blocked, blocked}
    assert_receive {:metric_batch, ^blocked, [_]}
    assert_receive {:metric_batch, healthy, [_]}
    assert blocked != healthy
    blocked_ref = Process.monitor(blocked)
    :sys.suspend(reporter)

    try do
      for _ <- 1..20_000,
          do: Observability.record(:gateway_rejections, 1, %{reason: :unauthorized})

      assert {:message_queue_len, length} = Process.info(reporter, :message_queue_len)
      assert length <= 2
    after
      :sys.resume(reporter)
    end

    assert %{capacity: 64, pending: 64, dropped: 19_936} = Reporter.stats()

    assert %{{"GatewayRejections", %{reason: :unauthorized}} => %{count: 65, sum: 65}} =
             Reporter.snapshot()

    assert_receive {:DOWN, ^blocked_ref, :process, ^blocked, :killed}, to_timeout(second: 2)
    _ = :sys.get_state(reporter)
    assert %{exports: 0} = Reporter.stats()
  end

  test "a throwing sink reports failure, clears its export and leaves the next flush usable" do
    start_supervised!({Reporter, sinks: [{TestSink, owner: self(), fail: true, block: true}]})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Observability.record(:web_5xx, 1)
        assert :ok = Reporter.flush()
        assert_receive {:metric_batch, worker, _}, 5_000
        assert_receive {:sink_blocked, ^worker}, 5_000
        monitor = Process.monitor(worker)
        send(worker, :release)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5_000

        cleared =
          Task.async(fn ->
            Stream.repeatedly(&Reporter.stats/0) |> Enum.find(&(&1.exports == 0))
          end)

        assert %{exports: 0} = Task.await(cleared)
      end)

    assert log =~ "metric_sink_failed"
    refute log =~ "secret content"
    assert Reporter.stats().exports == 0
    assert :ok = Reporter.flush()
  end
end
