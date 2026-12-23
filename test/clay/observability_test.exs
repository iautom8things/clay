defmodule Clay.ObservabilityTest do
  # shared: the application Reporter child is stopped and restarted
  use Clay.DataCase, async: false
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo
  import ExUnit.CaptureLog
  import Clay.StorageFixtures
  require Logger
  alias Clay.Observability
  alias Clay.Observability.{Metrics, Reporter, TestSink}

  setup do
    owner = self()
    handler = {__MODULE__, make_ref()}

    events = [
      [:clay, :metric],
      [:clay, :stage, :start],
      [:clay, :stage, :stop],
      [:clay, :provider, :usage]
    ]

    :ok = :telemetry.attach_many(handler, events, &__MODULE__.capture_event/4, owner)
    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  def capture_event(event, measurements, metadata, owner) do
    if self() == owner, do: send(owner, {:observed, event, measurements, metadata})
  end

  test "metrics carry only correlation IDs and never the caller's content" do
    assert Enum.map(Metrics.definitions(), & &1.id) == [:queue_age, :web_5xx]
    assert Enum.all?(Metrics.metrics(), &(&1.tags == []))
    assert Enum.all?(Metrics.metrics(), &(&1 in ClayWeb.Telemetry.metrics()))
    assert Reporter in Clay.Application.children()

    Observability.record(:web_5xx, 1, %{prompt: "secret"})
    assert_received {:observed, [:clay, :metric], %{value: 1}, metadata}

    assert Map.keys(metadata) |> Enum.sort() ==
             [:job_id, :metric, :project_id, :session_id, :tenant_id]
  end

  test "the installed primary filter removes raw messages, reports, metadata and report callbacks" do
    prompt = "Design the private canary fixture"
    url = "https://bucket.example/photo.jpg?X-Amz-Signature=private-signature"
    photo = "data:image/jpeg;base64,cHJpdmF0ZS1waG90bw=="
    tenant = Ecto.UUID.generate()

    log =
      capture_log([level: :debug], fn ->
        Logger.warning(prompt <> " " <> url)
        :logger.warning(~c"~s ~s", [prompt, url])

        Logger.warning(%{
          prompt: prompt,
          photos: [photo],
          signed_url: url,
          credentials: "private-key",
          nested: %{prompt => url}
        })

        Logger.warning(
          %{
            event: :stage_finished,
            tenant_id: tenant,
            stage: :export,
            outcome: :ok,
            duration_ms: 2,
            prompt: prompt
          },
          prompt: prompt,
          signed_url: url,
          photos: [photo],
          tenant_id: url,
          report_cb: fn _ -> {~c"~s", [prompt]} end
        )

        Logger.warning(%{
          event: :stage_finished,
          stage: prompt,
          tenant_id: tenant,
          duration_ms: 3
        })
      end)

    for secret <- [prompt, url, photo, "private-key", "private-signature"] do
      refute log =~ secret
    end

    assert log =~ "[REDACTED]"
    assert log =~ tenant
    assert log =~ "stage_finished"
    assert log =~ "duration_ms"
    assert %{filters: filters} = :logger.get_primary_config()
    assert Keyword.has_key?(filters, Clay.Observability.Redactor)
  end

  test "OTP crash logging cannot print a prompt or signed photo URL" do
    secret = "private crash prompt https://photos.example/private?X-Amz-Signature=private-key"

    log =
      capture_log(fn ->
        task =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 :crash -> raise secret
               end
             end}
          )

        ref = Process.monitor(task)
        send(task, :crash)
        assert_receive {:DOWN, ^ref, :process, ^task, {%RuntimeError{}, _stack}}
        Logger.flush()
      end)

    refute log =~ secret
    refute log =~ "private-key"
    assert log =~ "[REDACTED]"
  end

  test "stage telemetry carries all IDs, inherits nested context and restores caller metadata" do
    ids = Map.new(~w(tenant_id project_id session_id job_id)a, &{&1, Ecto.UUID.generate()})
    previous = Logger.metadata()

    assert {:ok, :result} =
             Observability.stage(:export, Map.put(ids, :prompt, "never emit"), fn ->
               Observability.stage(:normalize, %{}, fn -> {:ok, :result} end)
             end)

    assert Logger.metadata() == previous
    assert_received {:observed, [:clay, :stage, :start], _, metadata}
    assert metadata == Map.put(ids, :stage, :export)
    assert_received {:observed, [:clay, :stage, :stop], %{duration: duration}, metadata}
    assert duration >= 0
    assert metadata == Map.merge(ids, %{stage: :normalize, outcome: :ok})

    assert_raise RuntimeError, "private exception", fn ->
      Observability.stage(:export, ids, fn -> raise "private exception" end)
    end

    assert_received {:observed, [:clay, :stage, :stop], _,
                     %{stage: :export, outcome: :exception} = failed}

    refute Map.has_key?(failed, :reason)
    assert Logger.metadata() == previous
  end

  @tag :tmp_dir
  test "a failed job emits its correlation IDs and no message", %{
    tmp_dir: dir
  } do
    {_actor, project} = project_fixture(Path.join(dir, "project"))
    session = Ecto.UUID.generate()

    id =
      Clay.Jobs.start(project.id, "export", fn _ -> {:error, "private prompt"} end,
        session_id: session
      )

    log =
      capture_log([level: :info], fn ->
        assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)
      end)

    refute log =~ "private prompt"

    assert_received {:observed, [:clay, :stage, :stop], _,
                     %{job_id: ^id, session_id: ^session, stage: :export, outcome: :error} =
                       metadata}

    assert metadata.tenant_id == project.tenant_id
    assert metadata.project_id == project.id
  end

  test "provider categories and cache share exclude content" do
    Observability.provider_usage(%{session_id: Ecto.UUID.generate()}, %{
      "ordinary_input" => 10,
      "cache_write" => 20,
      "cache_read" => 70,
      "output" => 5,
      "estimated_cost_usd" => 0.01,
      "prompt" => "private"
    })

    assert_received {:observed, [:clay, :provider, :usage], usage, _}

    assert usage == %{
             ordinary_input: 10,
             cache_write: 20,
             cache_read: 70,
             output: 5,
             cache_read_share: 0.7,
             cost_usd: 0.01
           }
  end

  test "oversized categories stay unknown in the shared provider telemetry API" do
    Observability.provider_usage(%{}, %{
      "ordinary_input" => Integer.pow(10, 1000),
      "cache_write" => 0,
      "cache_read" => 1,
      "output" => 2
    })

    assert_received {:observed, [:clay, :provider, :usage],
                     %{ordinary_input: nil, cache_read_share: nil, output: 2}, _}
  end

  test "queue age measures the oldest due job and resets to zero when empty" do
    Observability.poll_queue()
    assert_received {:observed, [:clay, :metric], %{value: 0}, %{metric: :queue_age}}
    id = Clay.Jobs.start(Ecto.UUID.generate(), "export", fn _ -> {:ok, "ready"} end)
    job = Repo.get!(Clay.Jobs.Record, id)
    due = DateTime.add(DateTime.utc_now(), -180, :second)
    Repo.get!(Oban.Job, job.oban_id) |> Ecto.Changeset.change(scheduled_at: due) |> Repo.update!()
    Observability.poll_queue()
    assert_received {:observed, [:clay, :metric], %{value: age}, %{metric: :queue_age}}
    assert age >= 180
    assert %{success: 1} = Oban.drain_queue(queue: :pipeline)
    Observability.poll_queue()
    assert_received {:observed, [:clay, :metric], %{value: 0}, %{metric: :queue_age}}
  end

  test "local aggregates and configured sinks exclude IDs and survive a sink failure" do
    assert :ok = Supervisor.terminate_child(Clay.Supervisor, Reporter)
    on_exit(fn -> Supervisor.restart_child(Clay.Supervisor, Reporter) end)

    start_supervised!(
      {Reporter, sinks: [{TestSink, [owner: self(), fail: true]}, {TestSink, [owner: self()]}]}
    )

    for value <- [10, 20, 30, 40, 100] do
      Observability.record(:queue_age, value, %{
        tenant_id: Ecto.UUID.generate(),
        prompt: "secret"
      })
    end

    assert %{{"QueueAge", %{}} => %{count: 5, sum: 200, p50: 30, p95: 100}} =
             Reporter.snapshot()

    assert :ok = Reporter.flush()

    assert_receive {:metric_batch, _,
                    [%{name: "QueueAge", count: 5, sum: 200, labels: %{}} = sample]}

    refute Map.has_key?(sample, :tenant_id)
    refute Map.has_key?(sample, :prompt)
    assert_receive {:metric_batch, _, [^sample]}
  end

  test "Phoenix 5xx responses feed the application reporter" do
    before = Reporter.snapshot()

    :telemetry.execute([:phoenix, :endpoint, :stop], %{duration: 1}, %{
      conn: %Plug.Conn{status: 503}
    })

    :telemetry.execute([:phoenix, :endpoint, :stop], %{duration: 1}, %{
      conn: %Plug.Conn{status: 200}
    })

    log =
      capture_log(fn ->
        conn =
          Plug.Telemetry.call(
            Plug.Test.conn(:get, "/local-error"),
            Plug.Telemetry.init(event_prefix: [:phoenix, :endpoint])
          )

        error = %RuntimeError{
          message: "private-error https://photos.example/?X-Amz-Signature=secret"
        }

        assert_raise RuntimeError, ~r/private-error/, fn ->
          Phoenix.Endpoint.RenderErrors.__catch__(conn, :error, error, [],
            formats: [html: ClayWeb.ErrorHTML],
            layout: false
          )
        end
      end)

    refute log =~ "private-error"
    refute log =~ "X-Amz-Signature"

    after_samples = Reporter.snapshot()
    count = fn snapshot, key -> get_in(snapshot, [key, :count]) || 0 end
    assert count.(after_samples, {"Web5xx", %{}}) == count.(before, {"Web5xx", %{}}) + 2
  end
end
