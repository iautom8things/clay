defmodule Clay.Observability.ReporterTest do
  # shared: the application Reporter child is stopped and restarted
  use Clay.TestCase, async: false
  @moduletag area: :runner
  alias Clay.Observability
  alias Clay.Observability.{Reporter, TestSink}

  setup do
    :ok = Supervisor.terminate_child(Clay.Supervisor, Reporter)
    on_exit(fn -> Supervisor.restart_child(Clay.Supervisor, Reporter) end)
    :ok
  end

  test "reporter forwards the template router's counters without the template or text" do
    start_supervised!({Reporter, sinks: [{TestSink, owner: self()}]})
    route = [:clay, :template_router, :route]
    :telemetry.execute(route, %{duration: 1, score: 0.9}, %{outcome: :template, template: "hook"})
    :telemetry.execute(route, %{duration: 1, score: 0.2}, %{outcome: :agent, template: nil})
    Clay.TemplateRouter.answered(:used, "hook")
    Clay.TemplateRouter.answered(:used, "hook")
    Clay.TemplateRouter.answered(:declined, "hook")
    assert :ok = Reporter.flush()
    assert_receive {:metric_batch, _, data}

    assert Map.new(data, &{&1.name, &1.sum}) == %{
             "TemplateRoutes" => 2,
             "TemplateOffers" => 1,
             "TemplateOffersUsed" => 2,
             "TemplateOffersDeclined" => 1
           }

    refute inspect(data) =~ "hook"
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

    Observability.record(:web_5xx, 1)
    Reporter.flush()
    assert_receive {:sink_blocked, blocked}
    assert_receive {:metric_batch, ^blocked, [_]}
    assert_receive {:metric_batch, healthy, [_]}
    assert blocked != healthy
    blocked_ref = Process.monitor(blocked)
    :sys.suspend(reporter)

    try do
      for _ <- 1..20_000,
          do: Observability.record(:web_5xx, 1)

      assert {:message_queue_len, length} = Process.info(reporter, :message_queue_len)
      assert length <= 2
    after
      :sys.resume(reporter)
    end

    assert %{capacity: 64, pending: 64, dropped: 19_936} = Reporter.stats()

    assert %{{"Web5xx", %{}} => %{count: 65, sum: 65}} = Reporter.snapshot()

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
