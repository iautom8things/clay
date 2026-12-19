defmodule Clay.Gates.HostedWorkerTest do
  # The worker image with the real pinned Codex, launched from the request the
  # :docker adapter wrote, against hosted control, the TLS gateway, fake
  # OpenAI and MinIO, all reached at host.docker.internal. Local images only:
  # CLAY_HOSTED_WORKER_IMAGE names the image, CLAY_MINIO_ENDPOINT the store.
  # Everything commits, since the gateway reads through its own login, so the
  # test purges its tenant after.
  # shared: gateway sandbox mode and application children are replaced
  use Clay.GatewayCase, async: false
  @moduletag area: :runner
  @moduletag :integration

  import Clay.StorageFixtures
  import Ecto.Query

  alias Clay.{Chat, Repo}
  alias Clay.Gates.FakeOpenAI
  alias Clay.Gateway.Shapes
  alias Clay.Projects.Record
  alias Clay.Sandbox.{Attempt, Launcher}
  alias Clay.ScreeningFakes, as: Fake
  alias Clay.Storage.{Checkpoint, Checkpoints, S3}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :hosted_worker_container
  @moduletag :minio
  @moduletag :tmp_dir
  @moduletag timeout: to_timeout(minute: 20)

  setup %{tmp_dir: tmp} do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    # The worker reaches this machine as host.docker.internal; so does
    # control, for the storage URLs it signs.
    lookup = :inet_db.res_option(:lookup)
    :ok = :inet_db.set_lookup([:file | lookup -- [:file]])
    :ok = :inet_db.add_host({127, 0, 0, 1}, [~c"host.docker.internal"])

    on_exit(fn ->
      :inet_db.del_host({127, 0, 0, 1})
      :inet_db.set_lookup(lookup)
    end)

    {json, 0} =
      System.cmd("docker", ["image", "inspect", System.fetch_env!("CLAY_HOSTED_WORKER_IMAGE")])

    [%{"Id" => "sha256:" <> _ = image_id}] = Jason.decode!(json)

    minio = URI.parse(System.fetch_env!("CLAY_MINIO_ENDPOINT"))
    storage = %{minio_config() | endpoint: "http://host.docker.internal:#{minio.port}"}
    assert %{status: 200} = bucket_request(storage, :put)
    on_exit(fn -> delete_bucket(storage) end)

    %{port: port, ca: ca, cert: cert, key: key} = gateway(tmp)

    # Hosted, the gateway reaches its provider over HTTPS only: this fake
    # OpenAI serves the gateway's certificate, and this VM trusts the fixture
    # CA alone. The capture's Codex talks to the plain one.
    openai =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {FakeOpenAI, owner: self(), mode: :scripted},
           scheme: :https,
           ip: {127, 0, 0, 1},
           port: 0,
           certfile: cert,
           keyfile: key,
           startup_log: false},
          id: :fake_openai
        )
      )

    :ok = :public_key.cacerts_load(ca)
    on_exit(fn -> :public_key.cacerts_clear() end)
    capture = start_supervised!({FakeOpenAI, owner: self(), mode: :scripted})
    {state, sandbox} = Clay.SandboxAPI.start()

    profile = %{
      image: "clay-hosted-worker@" <> image_id,
      image_digest: image_id,
      network: "bridge",
      gateway_url: "https://host.docker.internal:#{port}",
      gateway_ca_pem: File.read!(ca)
    }

    sandbox = %{sandbox | profiles: %{design: profile, export: profile}}
    screening = [jev: Fake.endpoint(Fake.jev()), moderation: Fake.endpoint(Fake.moderation())]

    for {key, value} <- [
          hosted: true,
          session_signing_key: :crypto.strong_rand_bytes(32),
          screening: screening,
          sandbox: sandbox,
          project_storage: {S3, storage},
          gateway_model_keys: [openai: "gateway-provider-key-canary"],
          gateway_safety_key: String.duplicate("s", 32),
          gateway_openai_url: "https://127.0.0.1:#{FakeOpenAI.port(openai)}/v1",
          gateway_shapes_file: Path.join(tmp, "shapes.json"),
          "Elixir.Clay.Runner.Turn": [interval: 500]
        ] do
      env(key, value)
    end

    capture_shape(tmp, image_id, FakeOpenAI.port(capture))

    breaker_days = Repo.query!("SELECT day FROM usage_breaker_days").rows
    consumers = Repo.query!("SELECT consumer FROM worker_event_consumers").rows
    {scope, project} = Clay.SandboxAPI.paid_project()
    on_exit(fn -> purge(scope.tenant_id, project.id, breaker_days, consumers) end)

    dir = Path.join(tmp, "project")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "box.scad"), "cube(7);\n")
    Repo.update_all(from(p in Record, where: p.id == ^project.id), set: [dir: dir])

    start_supervised!(Clay.Runner.Promotion)
    start_supervised!(Clay.Runner.Replies)

    start_supervised!(
      {Clay.Runner.Notifications,
       repo: Repo, channel: "worker_commands", name: :hosted_worker_command_wakeups}
    )

    :erlang.trace_pattern({Launcher, :design, 2}, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace(:new, true, [:call])

    on_exit(fn ->
      :erlang.trace(:new, false, [:call])
      :erlang.trace_pattern({Launcher, :design, 2}, false, [:local])
    end)

    Phoenix.PubSub.subscribe(Clay.PubSub, Clay.Runner.Notifications.topic())
    start_supervised!({Clay.Agent, project.id})
    Chat.subscribe(project.id)

    %{state: state, scope: scope, project: project, image: image_id, storage: storage, tmp: tmp}
  end

  test "a turn edits and promotes, stopped and failed turns promote too, the message after a stop is answered, and a reply outlasts control's consumers",
       ctx do
    # A turn that edits the file and replies.
    :ok = Clay.Agent.send_message(ctx.project.id, "Make a 10 mm cube")
    attempt = launch(ctx)
    session = attempt.session_id
    answer(edit())
    answer(message("Box complete."))
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Box complete."}}, 120_000
    assert_receive {:agent, :idle}, 60_000
    assert version(ctx) == 1
    %Checkpoint{inserted_at: promoted, sha256: sha} = checkpoint(ctx, 1)
    assert DateTime.compare(promoted, written_at(session, "turn_completed")) == :lt
    assert archived(ctx, sha, "box.scad") == "cube(10);\n"

    # A turn stop kills while Codex waits on the model: it still promotes.
    :ok = Clay.Agent.send_message(ctx.project.id, "Make it red")
    {_held, _id, _body} = request()
    :ok = Clay.Agent.stop_turn(ctx.project.id)
    assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}, 120_000
    assert_receive {:agent, :idle}, 60_000
    assert version(ctx) == 2

    # The worker had the gateway cut the request Codex left, which fake
    # OpenAI never answers, so the corrected message is answered next.
    :ok = Clay.Agent.send_message(ctx.project.id, "Make it green")
    answer(message("Green it is."))
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Green it is."}}, 120_000
    assert_receive {:agent, :idle}, 60_000
    assert version(ctx) == 3

    # A turn the gateway fails (the model never answers): it promotes too.
    :ok = Clay.Agent.send_message(ctx.project.id, "Make it blue")
    {_request, _id, _body} = request()
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Agent error: " <> _}}, 120_000
    assert_receive {:agent, :idle}, 60_000
    assert version(ctx) == 4
    gateway_idle()

    # A reply with a NUL and over 64 KiB reaches the chat cleaned and cut to
    # fit, while control's consumers are down until the checkpoint is out.
    flush_requests()
    stop_supervised!(Clay.Runner.Promotion)
    stop_supervised!(Clay.Runner.Replies)
    :ok = Clay.Agent.send_message(ctx.project.id, "Describe it")
    long = "a\u0000b" <> String.duplicate("x", 70_000)
    answer(message(long))
    await_event(session, "checkpoint", 5)
    start_supervised!(Clay.Runner.Promotion)
    start_supervised!(Clay.Runner.Replies)

    assert_receive {:chat, %{"kind" => "assistant", "text" => "ab" <> rest = text}}, 120_000
    assert byte_size(text) == 65_525 and rest =~ ~r/\Ax+\z/
    assert_receive {:agent, :idle}, 60_000
    assert version(ctx) == 5

    {:ok, events} = Clay.Runner.events(session, 0, verify_artifacts: false)
    assert Enum.map(events, & &1["seq"]) == Enum.to_list(1..length(events))
    refute Enum.any?(events, &(&1["kind"] == "event_rejected"))
  end

  # The launch job's work, then the task: the container the launcher asked
  # for, on the real engine, with only the image swapped for the local one.
  defp launch(ctx) do
    attempt = await_attempt(ctx)
    {:ok, _} = Launcher.reconcile(attempt.id)

    [request] =
      for {"/containers/create", %{"Env" => env} = request} <- Agent.get(ctx.state, & &1.calls),
          Enum.member?(env, "CLAY_ATTEMPT_ID=" <> attempt.id),
          do: request

    refute Enum.any?(request["Env"], &String.starts_with?(&1, "CLAY_CAPABILITY"))
    name = "clay-hosted-" <> attempt.id
    on_exit(fn -> System.cmd("docker", ["rm", "-f", name], stderr_to_stdout: true) end)

    request = %{
      request
      | "Image" => ctx.image,
        "Env" => request["Env"] ++ ["ERL_FLAGS=+JMsingle true +S 2:2"]
    }

    assert {:ok, 201, _} =
             engine(:post, "/containers/create?platform=linux/amd64&name=" <> name, request)

    assert {:ok, 204, _} = engine(:post, "/containers/" <> name <> "/start", nil)
    attempt
  end

  defp engine(method, path, body) do
    {endpoint, 0} =
      System.cmd("docker", ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])

    socket = endpoint |> String.trim() |> String.replace_prefix("unix://", "")

    case Req.request(
           method: method,
           url: "http://localhost" <> path,
           unix_socket: socket,
           json: body,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} -> {:ok, status, body}
      error -> error
    end
  end

  defp await_attempt(ctx) do
    case Repo.one(
           from a in Attempt, where: a.user_id == ^ctx.scope.user.id and is_nil(a.terminal_at)
         ) do
      %Attempt{} = attempt ->
        attempt

      nil ->
        assert_receive {:trace, _, :return_from, {Launcher, :design, 2}, {:ok, %Attempt{}}},
                       10_000

        await_attempt(ctx)
    end
  end

  defp await_event(session_id, kind, count) do
    found =
      Repo.aggregate(
        from(e in "worker_events",
          where: e.session_id == type(^session_id, Ecto.UUID) and e.kind == ^kind
        ),
        :count
      )

    if found < count do
      assert_receive {:runner_wakeup, "worker_events", ^session_id}, 120_000
      await_event(session_id, kind, count)
    end
  end

  defp request do
    receive do
      {:openai_request, request, id, "/v1/responses", body, _headers} -> {request, id, body}
    after
      to_timeout(minute: 3) -> flunk("Codex sent no request through the gateway")
    end
  end

  defp gateway_idle,
    do: Clay.TestTasks.await_state(Clay.Gateway.Streams, &(&1.tasks == %{}), 30_000)

  defp archived(ctx, sha, name) do
    {:ok, archive} = S3.get(ctx.storage, Checkpoints.checkpoint_key(ctx.project.id, sha))
    path = Path.join(ctx.tmp, sha <> ".tar.zst")
    File.write!(path, archive)
    {contents, 0} = System.cmd("tar", ["-xOf", path, name])
    contents
  end

  # A request the gateway retried after fake OpenAI's 504 answers itself.
  defp flush_requests do
    receive do
      {:openai_request, _request, _id, _path, _body, _headers} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp answer(output) do
    {request, id, _body} = request()
    send(request, {:openai_response, id, [output]})
  end

  defp version(ctx), do: Repo.get!(Record, ctx.project.id).storage_version

  defp checkpoint(ctx, version),
    do: Repo.get_by!(Checkpoint, project_id: ctx.project.id, version: version)

  defp written_at(session_id, kind) do
    Repo.one!(
      from e in "worker_events",
        where: e.session_id == type(^session_id, Ecto.UUID) and e.kind == ^kind,
        select: type(e.inserted_at, :utc_datetime_usec),
        order_by: e.seq,
        limit: 1
    )
  end

  defp edit do
    %{
      "id" => "edit_box",
      "type" => "function_call",
      "call_id" => "edit_box",
      "name" => "exec_command",
      "namespace" => "functions",
      "arguments" => Jason.encode!(%{"cmd" => "printf 'cube(10);\\n' > box.scad"})
    }
  end

  defp message(text) do
    %{
      "id" => "box_message",
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    }
  end

  # The gateway admits only a registered request shape for the image. This
  # image's Codex is asked once, straight at fake OpenAI, by the acceptance
  # script, which builds its turn as the driver does (Clay's MCP on its
  # loopback), and that request's privileged prefix is registered.
  defp capture_shape(tmp, image_id, openai) do
    fixture = Path.join(tmp, "capture")
    work = Path.join(fixture, "work")
    File.mkdir_p!(work)
    File.chmod!(work, 0o777)

    File.write!(
      Path.join(fixture, "config.json"),
      Jason.encode!(%{
        "gateway_url" => "http://host.docker.internal:#{openai}/v1",
        "bootstrap" => false,
        "session_id" => Ecto.UUID.generate(),
        "capability" => "capture-capability",
        "checkpoint" => false,
        "mcp" => true
      })
    )

    capture =
      Task.async(fn ->
        System.cmd(
          "docker",
          ~w(run --rm --platform linux/amd64 --read-only --tmpfs /tmp --security-opt no-new-privileges
             --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add SETPCAP --cap-add KILL
             --cap-add DAC_OVERRIDE -e) ++
            [
              "ERL_FLAGS=+JMsingle true +S 2:2",
              "-v",
              "#{work}:/work",
              "-v",
              "#{fixture}:/acceptance:ro",
              "-v",
              "#{Path.expand("../../infra/codex/worker.exs", __DIR__)}:/worker.exs:ro",
              image_id,
              "/opt/clay/release/bin/clay",
              "eval",
              ~s|Code.eval_file("/worker.exs")|
            ],
          stderr_to_stdout: true
        )
      end)

    {request, id, body} = request()
    send(request, {:openai_response, id, [message("Captured.")]})
    assert {_output, 0} = Task.await(capture, to_timeout(minute: 3))
    [tools | _] = prefix = Enum.take(body["input"], 3)

    File.write!(
      Path.join(tmp, "shapes.json"),
      Jason.encode!(%{
        image_id => %{
          "request_format" => "codex_input",
          "image_digest" => image_id,
          "input_prefix_sha256" => Shapes.input_hash(prefix),
          "tools_sha256" => Shapes.hash(tools["tools"]),
          "codex_version" => Clay.Agent.Codex.Hosted.version()
        }
      })
    )
  end

  defp gateway(tmp) do
    for child <- Clay.Application.children(:gateway),
        Supervisor.child_spec(child, []).id in [
          Clay.Gateway.Limits,
          Clay.Gateway.TPMBudget,
          Clay.Gateway.Provider,
          Clay.Gateway.BootstrapAdmission,
          Clay.Gateway.StreamSupervisor,
          Clay.Gateway.Streams,
          Clay.Gateway.Drain,
          ClayGateway.Endpoint
        ],
        do: start_supervised!(child)

    Clay.TLSFixtures.gateway_listener(tmp, "host.docker.internal")
  end

  defp purge(tenant_id, project_id, breaker_days, consumers) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!(
        "DELETE FROM screen_decisions WHERE request_id IN (SELECT id FROM usage_reservations WHERE tenant_id = $1)",
        [Ecto.UUID.dump!(tenant_id)]
      )

      {:ok, :ok} = Repo.transaction(fn -> Clay.Retention.Data.purge(tenant_id, [project_id]) end)

      for [day] <- Repo.query!("SELECT day FROM usage_breaker_days").rows -- breaker_days do
        Repo.query!(
          "DELETE FROM oban_jobs WHERE worker = 'Clay.Usage.BreakerPage' AND args->>'day' = $1",
          [Date.to_iso8601(day)]
        )

        Repo.query!("DELETE FROM usage_breaker_days WHERE day = $1", [day])
      end

      for [consumer] <-
            Repo.query!("SELECT consumer FROM worker_event_consumers").rows -- consumers,
          do: Repo.query!("DELETE FROM worker_event_consumers WHERE consumer = $1", [consumer])
    end)
  end

  defp env(key, value) do
    previous = Application.fetch_env(:clay, key)
    Application.put_env(:clay, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:clay, key, old)
        :error -> Application.delete_env(:clay, key)
      end
    end)
  end
end
