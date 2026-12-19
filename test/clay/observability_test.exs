defmodule Clay.ObservabilityTest do
  # shared: application config hosted, role is global
  use Clay.DataCase, async: false
  @moduletag area: :runner
  use Oban.Testing, repo: Clay.Repo
  import ExUnit.CaptureLog
  import Clay.AccountsFixtures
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

  test "the ten metrics match section 6 and expose only bounded dimensions" do
    assert Enum.map(Metrics.definitions(), & &1.id) == [
             :queue_age,
             :task_start_latency,
             :image_pull_time,
             :sandbox_minutes,
             :gateway_rejections,
             :tpm_used,
             :ledger_spend_rate,
             :reaper_actions,
             :failed_promotions,
             :web_5xx
           ]

    assert Enum.map(Metrics.metrics(), & &1.tags) == [
             [],
             [],
             [],
             [],
             [:reason],
             [],
             [],
             [:action],
             [],
             []
           ]

    assert Enum.all?(Metrics.metrics(), &(&1 in ClayWeb.Telemetry.metrics()))

    for role <- [:control, :gateway, :worker] do
      assert Reporter in Clay.Application.children(role)
    end

    for n <- 1..100 do
      Observability.record(:gateway_rejections, 1, %{reason: "unbounded-#{n}", prompt: "secret"})
      assert_received {:observed, [:clay, :metric], %{value: 1}, %{reason: :other} = metadata}

      assert Map.keys(metadata) |> Enum.sort() == [
               :job_id,
               :metric,
               :project_id,
               :reason,
               :session_id,
               :tenant_id
             ]
    end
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
  test "real job construction and failed promotion emit correlation and numeric failures", %{
    tmp_dir: dir
  } do
    {actor, project} = project_fixture(Path.join(dir, "project"))
    session = Ecto.UUID.generate()

    id =
      Clay.Jobs.start(project.id, "export", fn _ -> {:error, "private prompt"} end,
        session_id: session
      )

    log =
      capture_log([level: :info], fn ->
        assert %{cancelled: 1} = Oban.drain_queue(queue: :pipeline)

        assert {:error, :invalid_claim} =
                 Clay.Storage.Checkpoints.promote(actor, project, "token", 0, %{})
      end)

    refute log =~ "private prompt"

    assert_received {:observed, [:clay, :stage, :stop], _,
                     %{job_id: ^id, session_id: ^session, stage: :export, outcome: :error} =
                       metadata}

    assert metadata.tenant_id == project.tenant_id
    assert metadata.project_id == project.id
    assert_received {:observed, [:clay, :metric], %{value: 1}, %{metric: :failed_promotions}}
  end

  test "ledger polling counts settled dollars and sandbox minutes once across retries" do
    tenant = user_fixture().tenant_id
    # Postgres admits on its own clock, which can trail this one.
    start = DateTime.add(DateTime.utc_now(), -1, :minute)

    {:ok, _} =
      Clay.Usage.configure_account(tenant, :credits, start, DateTime.shift(start, month: 1))

    {:ok, _} = Clay.Usage.top_up(tenant, :starter, "observability")
    session = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    {:ok, _} = Clay.Usage.reserve(tenant, session, id, 10, sandbox_seconds: 120)
    {:ok, _} = Clay.Usage.settle(tenant, id, 2, sandbox_seconds: 120)
    {:ok, _} = Clay.Usage.settle(tenant, id, 2, sandbox_seconds: 120)
    Observability.poll_ledger()
    assert_received {:observed, [:clay, :metric], %{value: spend}, %{metric: :ledger_spend_rate}}
    assert_in_delta spend, 0.08, 0.000001
    assert_received {:observed, [:clay, :metric], %{value: minutes}, %{metric: :sandbox_minutes}}
    assert minutes == 2
  end

  test "provider categories and cache share exclude content and feed TPM" do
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

    assert_received {:observed, [:clay, :metric], %{value: 105}, %{metric: :tpm_used}}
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

    refute_received {:observed, [:clay, :metric], _, %{metric: :tpm_used}}
  end

  @tag :tmp_dir
  test "hosted and worker CLI accounting cannot supply authoritative gateway TPM", %{
    tmp_dir: directory
  } do
    File.write!(Path.join(directory, "usage.scad"), "cube(1);")
    {_actor, project} = project_fixture(directory)
    previous = Map.new([:role, :hosted], &{&1, Application.fetch_env(:clay, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    state =
      Clay.Agent.Usage.put(Clay.Agent.Usage.new(), :turn, %{
        "ordinary_input" => 10,
        "cache_write" => 0,
        "cache_read" => 5,
        "output" => 2
      })

    for {role, hosted} <- [worker: true, worker: false, control: true] do
      Application.put_env(:clay, :role, role)
      Application.put_env(:clay, :hosted, hosted)

      if hosted do
        assert Clay.Agent.Usage.record(project.id, "claude", state) == nil
        refute_received {:observed, [:clay, :provider, :usage], _, _}
      else
        assert %{"ordinary_input" => 10} = Clay.Agent.Usage.record(project.id, "claude", state)

        assert_received {:observed, [:clay, :provider, :usage],
                         %{ordinary_input: 10, cache_read: 5, output: 2}, _}
      end

      refute_received {:observed, [:clay, :metric], _, %{metric: :tpm_used}}
    end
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
      Observability.record(:task_start_latency, value, %{
        tenant_id: Ecto.UUID.generate(),
        prompt: "secret"
      })
    end

    assert %{{"TaskStartLatency", %{}} => %{count: 5, sum: 200, p50: 30, p95: 100}} =
             Reporter.snapshot()

    assert :ok = Reporter.flush()

    assert_receive {:metric_batch, _,
                    [%{name: "TaskStartLatency", count: 5, sum: 200, labels: %{}} = sample]}

    refute Map.has_key?(sample, :tenant_id)
    refute Map.has_key?(sample, :prompt)
    assert_receive {:metric_batch, _, [^sample]}
  end

  test "Phoenix 5xx and gateway refusals feed the application reporter" do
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

    socket = %Phoenix.Socket{}
    transport = {%{}, socket}

    assert {:stop, :normal, 1009, ^transport} =
             ClayGateway.RunnerSocket.handle_in({String.duplicate("x", 131_073), %{}}, transport)

    after_samples = Reporter.snapshot()
    count = fn snapshot, key -> get_in(snapshot, [key, :count]) || 0 end
    assert count.(after_samples, {"Web5xx", %{}}) == count.(before, {"Web5xx", %{}}) + 2

    assert count.(after_samples, {"GatewayRejections", %{reason: :frame_too_large}}) ==
             count.(before, {"GatewayRejections", %{reason: :frame_too_large}}) + 1
  end
end
