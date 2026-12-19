defmodule Clay.Runner.HostedTurnTest do
  # A hosted turn end to end: control and the TLS gateway in this VM, the
  # worker driver in its own (Clay.Hosted.role/0 is global), launched through
  # the :docker adapter against the fake Docker API, with MinIO holding the
  # checkpoints and a stand-in codex. The gateway reads through its own
  # login, so everything commits, and the test purges its tenant after.
  # shared: the gateway sandbox mode and application role config
  use Clay.GatewayCase, async: false
  @moduletag area: :runner
  @moduletag :integration
  use Oban.Testing, repo: Clay.Repo

  import Clay.StorageFixtures
  import Ecto.Query
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Clay.{Chat, FitClaims, Repo, Settings, Uploads}
  alias Clay.FitClaims.{Claim, PhotoJob}
  alias Clay.Gates.{FakeOpenAI, Fixtures}
  alias Clay.Gateway.Shapes
  alias Clay.Projects.Record
  alias Clay.Sandbox.{Attempt, Launcher}
  alias Clay.Sessions.Session
  alias Clay.ScreeningFakes, as: Fake
  alias Clay.Storage.{Checkpoint, Checkpoints, S3}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :minio
  @moduletag :tmp_dir
  @moduletag timeout: to_timeout(minute: 5)

  @endpoint ClayWeb.Endpoint

  setup %{tmp_dir: tmp} do
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:clay, :repo, :query],
        fn _, _, metadata, _ ->
          if metadata.query == "commit" or
               (String.contains?(metadata.query, "sandbox_attempts") and
                  String.starts_with?(metadata.query, ["INSERT", "UPDATE"])),
             do: send(owner, :attempt_changed)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    storage = minio_config()
    assert %{status: 200} = bucket_request(storage, :put)
    on_exit(fn -> delete_bucket(storage) end)

    %{port: port, ca: ca} = tls = gateway(tmp)
    {state, sandbox} = Clay.SandboxAPI.start()

    gateway = %{gateway_url: "https://localhost:#{port}", gateway_ca_pem: File.read!(ca)}
    sandbox = update_in(sandbox, [:profiles, :design], &Map.merge(&1, gateway))

    for {key, value} <- [
          hosted: true,
          session_signing_key: :crypto.strong_rand_bytes(32),
          screening: [
            jev: Fake.endpoint(Fake.jev()),
            moderation: Fake.endpoint(Fake.moderation())
          ],
          sandbox: sandbox,
          project_storage: {S3, storage},
          download_origin: "https://download.clay.test",
          "Elixir.Clay.Runner.Turn": [interval: 100, poll: 500]
        ] do
      env(key, value)
    end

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
       repo: Repo, channel: "worker_commands", name: :hosted_turn_command_wakeups}
    )

    start_supervised!({Clay.Agent, project.id})
    Chat.subscribe(project.id)
    fake_codex(Path.join(tmp, "codex"))

    %{
      state: state,
      scope: scope,
      project: project,
      storage: storage,
      tmp: tmp,
      project_dir: dir,
      tls: tls
    }
  end

  test "a message runs on the worker, promotes v1 before turn_completed and replies; the next session restores it",
       ctx do
    conn = conn(ctx.scope)
    {:ok, view, _html} = live(conn, "/p/#{ctx.project.id}")

    :ok = Clay.Agent.send_message(ctx.project.id, "Make a cube")
    {attempt, _worker} = launch(ctx, "first")

    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a 10 mm cube."}}, 60_000
    assert_receive {:agent, :idle}, 60_000
    session = attempt.session_id

    # Control's mirror: the worker's render, and the card on the projects page.
    assert %{success: 1} = Oban.drain_queue(queue: :mirror)
    assert_push_event(view, "viewer:scene", %{"objects" => [%{"url" => url}]})
    assert url =~ ~r"^/project-assets/#{ctx.project.id}/\.clay/out/objects/main\.stl\?v="
    assert render(view) =~ "/project-assets/#{ctx.project.id}/.clay/out/scene.json"

    # The URL serves the mirrored mesh, through the download origin.
    handoff = conn |> get(url) |> redirected_to()

    fetched =
      build_conn() |> Plug.Conn.put_req_header("origin", ClayWeb.Endpoint.url()) |> get(handoff)

    mesh = Path.join(ctx.project_dir, ".clay/out/objects/main.stl")
    assert fetched.resp_body == File.read!(mesh)
    # A binary STL: an 80-byte header, the triangle count, then triangles.
    assert byte_size(fetched.resp_body) > 84

    {:ok, projects_view, html} = live(conn, "/")
    assert html =~ "/project-assets/#{ctx.project.id}/.clay/out/card.png"
    GenServer.stop(view.pid)
    GenServer.stop(projects_view.pid)

    assert Repo.get!(Record, ctx.project.id).storage_version == 1

    %Checkpoint{inserted_at: promoted, sha256: sha} =
      Repo.get_by!(Checkpoint, project_id: ctx.project.id)

    assert DateTime.compare(promoted, written_at(session, "turn_completed")) == :lt

    assert [
             {"restore", %{"version" => 0, "source" => "cube(7);\n"}},
             {"turn", %{"fresh" => true}},
             {"stage", %{"fields" => fields}},
             {"checkpoint", %{"version" => 1}}
           ] = commands(session)

    assert {:error, :not_found} = S3.head(ctx.storage, Jason.decode!(fields)["key"])
    assert {:ok, _} = S3.head(ctx.storage, Checkpoints.checkpoint_key(ctx.project.id, sha))
    thread = File.read!(Path.join(ctx.tmp, "first/project/.clay/codex/clay-thread"))

    # A new session restores version 1 from its signed GET and resumes the thread.
    {:ok, _} = Launcher.stop(attempt.id)
    {:ok, %{state: :stopped}} = Launcher.reconcile(attempt.id)

    :ok = Clay.Agent.send_message(ctx.project.id, "Make it bigger")
    {next, _worker} = launch(ctx, "second")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a 10 mm cube."}}, 60_000
    assert_receive {:agent, :idle}, 60_000

    assert [{"restore", %{"version" => 1, "url" => _}}, {"turn", turn} | _] =
             commands(next.session_id)

    refute Map.has_key?(turn, "fresh")
    assert Repo.get!(Record, ctx.project.id).storage_version == 2
    assert File.read!(Path.join(ctx.tmp, "first/codex.log")) =~ "exec resume #{thread}"
  end

  @tag timeout: to_timeout(minute: 8)
  test "a turn stopped at its deadline, its settle held the full 60 s, promotes and mirrors before the lease ends",
       ctx do
    # The settle's render never finishes: OpenSCAD hangs.
    openscad = Path.join(ctx.tmp, "openscad")
    File.write!(openscad, "#!/bin/sh\nsleep 600\n")
    File.chmod!(openscad, 0o755)

    :ok = Clay.Agent.send_message(ctx.project.id, "HOLD until the deadline")

    # A lease Dispatch still takes (five minutes and more), so its deadline,
    # three minutes before the lease ends, comes about two and a half minutes in.
    lease = DateTime.utc_now() |> DateTime.add(5 * 60 + 40) |> DateTime.truncate(:second)

    {attempt, _worker} =
      launch(ctx, "deadline",
        env: [{"CLAY_OPENSCAD", openscad}],
        opened: fn session_id ->
          assert {1, _} =
                   Repo.update_all(from(s in Session, where: s.id == ^session_id),
                     set: [lease_expires_at: lease]
                   )
        end
      )

    assert_receive {:agent, :idle}, to_timeout(minute: 6)
    assert [{"restore", _}, {"turn", _}, {"stop", _} | _] = commands(attempt.session_id)

    %Checkpoint{inserted_at: promoted} = Repo.get_by!(Checkpoint, project_id: ctx.project.id)
    assert DateTime.compare(promoted, lease) == :lt
    assert %{success: 1} = Oban.drain_queue(queue: :mirror)
    assert DateTime.compare(DateTime.utc_now(), lease) == :lt

    mirror = Path.join(ctx.project_dir, ".clay/mirror.json")
    assert %{"version" => 1} = mirror |> File.read!() |> Jason.decode!()
    # The settle was cut: no manifest and no revision travel, and the chat
    # says so.
    refute File.exists?(Path.join(ctx.project_dir, ".clay/out/scene.json"))
    refute File.exists?(Path.join(ctx.project_dir, ".clay/history"))

    assert "Clay didn't finish drawing this version. Ask Clay to draw it again." in for(
             %{"kind" => "status", "text" => text} <- Chat.history(ctx.project),
             do: text
           )
  end

  @tag :openscad
  test "the worker's Codex reaches Clay's tools on loopback, and the checkpoint keeps what they made",
       ctx do
    mcp_codex(Path.join(ctx.tmp, "codex"))
    :ok = Clay.Agent.send_message(ctx.project.id, "Make a hook")
    {_attempt, _worker} = launch(ctx, "first")

    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a hook."}}, 120_000
    assert_receive {:agent, :idle}, 60_000

    calls = ctx.tmp |> Path.join("first/calls.json") |> File.read!() |> Jason.decode!()
    assert [%{"isError" => false}, %{"isError" => false}] = calls

    assert Repo.get!(Record, ctx.project.id).storage_version == 1
    %Checkpoint{sha256: sha} = Repo.get_by!(Checkpoint, project_id: ctx.project.id)

    {:ok, archive} =
      S3.get(ctx.storage, Checkpoints.checkpoint_key(ctx.project.id, sha))

    path = Path.join(ctx.tmp, "checkpoint.tar.zst")
    File.write!(path, archive)
    {names, 0} = System.cmd("sh", ["-c", ~s(zstd -dc "$0" | tar -tf -), path])
    assert "hook.scad" in String.split(names, "\n")

    {scene, 0} = System.cmd("sh", ["-c", ~s(zstd -dc "$0" | tar -xOf - .clay/scene.json), path])

    objects = Jason.decode!(scene)["objects"]
    assert %{"source" => %{"file" => "hook.scad"}} = Enum.find(objects, &(&1["id"] == "hook"))
  end

  @tag :openscad
  test "the worker renders with the tenant's printer and measured fit", ctx do
    # The tenant prints on an A1 mini with a measured PLA slip of 0.35 mm; the
    # X1C, Clay's default printer, has no measured fit.
    :ok = Settings.put_preferences(ctx.scope, %{"printer" => "a1mini"})
    {:ok, _} = Settings.put_fit(ctx.scope, "a1mini", "pla", %{"slip" => 0.35})

    # 100 times the slip gap tall, so the height reads the fit: the defaults make it 20 mm.
    File.write!(Path.join(ctx.project_dir, "box.scad"), """
    include <.clay/clay.scad>
    cube([10, 10, clay_fit("slip") * 100]);
    """)

    mcp_codex(Path.join(ctx.tmp, "codex"), [["render", %{}]], "Made a peg.")
    :ok = Clay.Agent.send_message(ctx.project.id, "Make a peg")
    {attempt, _worker} = launch(ctx, "first")

    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a peg."}}, 120_000
    assert_receive {:agent, :idle}, 60_000

    assert [{"restore", %{"settings" => settings}} | _] = commands(attempt.session_id)

    assert %{"printer" => "a1mini", "fits" => %{"a1mini/pla" => %{"slip" => 0.35}}} =
             Jason.decode!(settings)

    calls = ctx.tmp |> Path.join("first/calls.json") |> File.read!() |> Jason.decode!()
    assert [%{"isError" => false, "text" => text}] = calls
    assert text =~ "main (part): 10 x 10 x 35 mm"

    # The settle's render, mirrored to control.
    assert %{success: 1} = Oban.drain_queue(queue: :mirror)
    stl = Path.join(ctx.project_dir, ".clay/out/objects/main.stl")
    assert_in_delta Enum.at(Clay.Assembly.Stl.stats(stl).bbox.size, 2), 35.0, 1.0e-6
  end

  test "a staged mat photo opens a claim through the worker, and a turn that changes only its part settles it",
       ctx do
    # Hosted fit claims on, an upload bucket, and fit credit to give back.
    uploads = minio_config()
    assert %{status: 200} = bucket_request(uploads, :put)
    on_exit(fn -> delete_bucket(uploads) end)
    env(:upload_s3, uploads)
    env(:fit_claims, Map.put(Application.fetch_env!(:clay, :fit_claims), "hosted", true))
    account = Repo.get!(Clay.Usage.Account, ctx.scope.tenant_id)

    {:ok, _} =
      Clay.Usage.grant(
        ctx.scope.tenant_id,
        :fit,
        50,
        "monthly-fit",
        account.period_start,
        account.period_end
      )

    start_supervised!({Clay.FitClaims.Consumer, on: true})
    parts_codex(Path.join(ctx.tmp, "codex"))

    # The first turn makes a lid and a base, and promotes them as v1.
    :ok = Clay.Agent.send_message(ctx.project.id, "Make a lid and a base")
    {attempt, _worker} = launch(ctx, "first")
    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a lid and a base."}}, 60_000
    assert_receive {:agent, :idle}, 60_000
    assert Repo.get!(Record, ctx.project.id).storage_version == 1

    # The browser stages the mat photo, with its SHA-256, for a claim on the lid.
    data =
      File.read!(Application.app_dir(:clay, "priv/static/gallery/fit-coupon/clay-mat-a4.png"))

    {:ok, post} = Uploads.PostPolicy.sign(uploads, ctx.project.id, "mat.png")
    checksum = :crypto.hash(:sha256, data) |> Base.encode64()

    fields =
      Enum.to_list(post.fields) ++
        [{"x-amz-checksum-sha256", checksum}, {"file", {data, filename: "mat.png"}}]

    assert %{status: 204} =
             Req.post!(S3.url(uploads, ""), form_multipart: fields, retry: false)

    key = post.fields["key"]
    metadata = %{key: key, signed_at: DateTime.to_iso8601(DateTime.utc_now())}
    entry = %{client_name: "mat.png", client_size: byte_size(data)}
    :ok = PhotoJob.stage(ctx.project, metadata, entry, "lid")

    # The job hands it to the session's worker, which checks it and claims.
    args = %{project_id: ctx.project.id, key: key, part: "lid"}
    assert {:snooze, 30} = perform_job(PhotoJob, args)

    assert [{"fit_photo", %{"key" => ^key, "part" => "lid"}}] =
             Enum.filter(commands(attempt.session_id), &match?({"fit_photo", _}, &1))

    assert_receive {:chat, %{"kind" => "fit_claim", "opened" => true, "part" => "lid"}}, 60_000
    assert :ok = perform_job(PhotoJob, args)
    sha = Clay.Storage.sha256(data)

    assert %{"lid" => %Claim{photo: ^key, photo_sha256: ^sha, settled_at: nil}} =
             FitClaims.by_part(ctx.project)

    # A turn that changes only the lid settles it.
    :ok = Clay.Agent.send_message(ctx.project.id, "WIDEN the lid")

    assert_receive {:chat, %{"kind" => "fit_claim", "title" => "Fit claim settled: " <> _}},
                   60_000

    assert %{"lid" => %Claim{settled_at: %DateTime{}, revision: 2}} =
             FitClaims.by_part(ctx.project)

    assert Repo.get!(Record, ctx.project.id).storage_version == 2
  end

  test "a stop cuts the model request Codex left, so the corrected message sent next is answered",
       ctx do
    model_provider(ctx)
    model_codex(ctx.tmp)

    :ok = Clay.Agent.send_message(ctx.project.id, "Make a cube")
    {attempt, _worker} = launch(ctx, "first")
    assert_receive {:openai_request, _held, _id, "/v1/responses", _body, _headers}, 60_000

    # Fake OpenAI never answers the first request: stop kills Codex while it waits.
    :ok = Clay.Agent.stop_turn(ctx.project.id)
    assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}, 60_000
    assert_receive {:agent, :idle}, 60_000

    sent = System.monotonic_time(:millisecond)
    :ok = Clay.Agent.send_message(ctx.project.id, "Make a sphere instead")
    assert_receive {:openai_request, provider, id, "/v1/responses", _body, _headers}, 30_000
    waited = System.monotonic_time(:millisecond) - sent
    assert waited < 10_000, "the corrected message reached the model after #{waited} ms"
    send(provider, {:openai_response, id, [message("Made a sphere.")]})

    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a sphere."}}, 60_000
    assert_receive {:agent, :idle}, 60_000
    refute_received {:chat, %{"text" => "Agent error" <> _}}

    # A cut on the OpenAI route settles its whole hold; the
    # answered request its usage.
    assert [{"settled", hold, hold}, {"settled", _hold, used}] =
             model_reservations(attempt.session_id)

    assert Decimal.equal?(used, "0.0052")
  end

  test "a stop reaches a request waiting for a saturated TPM budget, so the corrected message is admitted at once",
       ctx do
    model_provider(ctx)
    model_codex(ctx.tmp)
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :tpm_clock))
    stop_supervised!(Clay.Gateway.TPMBudget)

    start_supervised!(
      {Clay.Gateway.TPMBudget, limit: 1_000_000, clock: fn -> Agent.get(clock, & &1) end}
    )

    {:ok, saturating} = Clay.Gateway.TPMBudget.acquire(1_000_000)
    handler = "hosted-queued-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:clay, :gateway, :tpm, :queued],
      fn _, _, _, owner -> send(owner, :budget_queued) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = Clay.Agent.send_message(ctx.project.id, "Make a cube")
    {attempt, _worker} = launch(ctx, "first")
    assert_receive :budget_queued, 60_000

    :ok = Clay.Agent.stop_turn(ctx.project.id)
    assert_receive {:chat, %{"kind" => "status", "text" => "Stopped."}}, 60_000
    assert_receive {:agent, :idle}, 60_000
    assert %{queued: 0} = Clay.Gateway.TPMBudget.status()

    sent = System.monotonic_time(:millisecond)
    :ok = Clay.Agent.send_message(ctx.project.id, "Make a sphere instead")
    assert_receive :budget_queued, 30_000
    waited = System.monotonic_time(:millisecond) - sent
    assert waited < 10_000, "the corrected message was admitted after #{waited} ms"
    refute_received {:openai_request, _, _, _, _, _}

    :ok = Clay.Gateway.TPMBudget.complete(saturating)
    Agent.update(clock, fn _ -> to_timeout(minute: 1) end)
    assert %{queued: 0} = Clay.Gateway.TPMBudget.status()
    assert_receive {:openai_request, provider, id, "/v1/responses", _body, _headers}, 30_000
    send(provider, {:openai_response, id, [message("Made a sphere.")]})

    assert_receive {:chat, %{"kind" => "assistant", "text" => "Made a sphere."}}, 60_000
    assert_receive {:agent, :idle}, 60_000
    refute_received {:chat, %{"text" => "Agent error" <> _}}

    # The stopped request was never sent, so it settled zero.
    assert [{"settled", _hold, cut}, {"settled", _, used}] =
             model_reservations(attempt.session_id)

    assert Decimal.equal?(cut, 0)
    assert Decimal.equal?(used, "0.0052")
  end

  # The launch job's work, then the task itself: a worker VM with the
  # environment the launcher gave the container, plus `:env`. `:opened` gets
  # the session's id once reconcile opens it, before the worker bootstraps.
  defp launch(ctx, name, opts \\ []) do
    attempt = await_attempt(ctx)
    {:ok, _} = Launcher.reconcile(attempt.id)
    if opened = opts[:opened], do: opened.(Repo.get!(Attempt, attempt.id).session_id)

    [env] =
      for {"/containers/create", %{"Env" => env}} <- Agent.get(ctx.state, & &1.calls),
          Enum.member?(env, "CLAY_ATTEMPT_ID=" <> attempt.id),
          do: env

    assert Enum.any?(env, &String.starts_with?(&1, "CLAY_BOOTSTRAP_TOKEN="))
    assert Enum.any?(env, &String.starts_with?(&1, "CLAY_GATEWAY_CA_PEM=-----BEGIN"))
    work = Path.join(ctx.tmp, name)

    node =
      {Clay.DurableNode,
       owner: self(),
       script: "test/support/worker_node.exs",
       env:
         Enum.map(env, &(&1 |> String.split("=", parts: 2) |> List.to_tuple())) ++
           [
             {"MIX_ENV", "test"},
             {"CLAY_HOSTED", "true"},
             {"CLAY_WORK", work},
             {"CLAY_FAKE_CODEX", Path.join(ctx.tmp, "codex")}
           ] ++ Keyword.get(opts, :env, [])}

    worker = start_supervised!(Supervisor.child_spec(node, id: name, restart: :temporary))

    assert_receive {:durable_node, ^worker, %{"role" => "worker", "pid" => os_pid}}, 60_000
    # Its driver would reconnect forever: the test's teardown ends the VM.
    on_exit(fn -> assert exited?(os_pid) end)
    {Repo.get!(Attempt, attempt.id), worker}
  end

  # Fake OpenAI over HTTPS, with the gateway's certificate, holding each model
  # request until the test answers it; the gateway takes the fixture request's
  # shape for the sandbox's image.
  defp model_provider(ctx) do
    openai =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {FakeOpenAI, owner: self(), mode: :scripted},
           scheme: :https,
           ip: {127, 0, 0, 1},
           port: 0,
           certfile: ctx.tls.cert,
           keyfile: ctx.tls.key,
           startup_log: false},
          id: :fake_openai
        )
      )

    :ok = :public_key.cacerts_load(ctx.tls.ca)
    on_exit(fn -> :public_key.cacerts_clear() end)

    body = Fixtures.request()
    digest = "sha256:" <> String.duplicate("a", 64)
    shapes = Path.join(ctx.tmp, "shapes.json")

    File.write!(
      shapes,
      Jason.encode!(%{
        digest => %{
          "image_digest" => digest,
          "instruction_prefix" => body["instructions"],
          "instruction_sha256" =>
            "sha256:" <> Base.encode16(:crypto.hash(:sha256, body["instructions"]), case: :lower),
          "tools_sha256" => Shapes.hash(body["tools"]),
          "codex_version" => "fixture"
        }
      })
    )

    File.write!(Path.join(ctx.tmp, "model_request.json"), Jason.encode!(body))

    for {key, value} <- [
          gateway_model_keys: [openai: "gateway-provider-key-canary"],
          gateway_safety_key: String.duplicate("s", 32),
          gateway_openai_url: "https://127.0.0.1:#{FakeOpenAI.port(openai)}/v1",
          gateway_shapes_file: shapes
        ],
        do: env(key, value)
  end

  # Sends the fixture request to the gateway Codex is configured with, as the
  # session, and prints the reply from its stream, or the refusal as Codex
  # does.
  defp model_codex(tmp) do
    script = Path.join(tmp, "model_codex.py")

    File.write!(script, """
    import json, os, re, ssl, sys, urllib.error, urllib.request, uuid

    def emit(event):
        print(json.dumps(event), flush=True)

    request_path, args = sys.argv[1], sys.argv[2:]
    emit({"type": "thread.started", "thread_id": str(uuid.uuid4())})
    base = next(re.search(r'base_url="([^"]+)"', arg).group(1) for arg in args if arg.startswith("model_providers.clay_gateway="))
    headers = {"Authorization": "Bearer " + os.environ["CLAY_SESSION_CAPABILITY"], "Content-Type": "application/json"}
    request = urllib.request.Request(base + "/responses", open(request_path, "rb").read(), headers)
    context = ssl.create_default_context(cafile=os.environ["SSL_CERT_FILE"])
    # The fixture CA has no key usage extension, which Python 3.13 requires by default.
    context.verify_flags &= ~ssl.VERIFY_X509_STRICT
    try:
        with urllib.request.urlopen(request, context=context, timeout=120) as response:
            lines = response.read().decode().splitlines()
    except urllib.error.HTTPError as error:
        emit({"type": "turn.failed", "error": {"message": f"{error.code} {error.read().decode()}"}})
        sys.exit(1)
    for line in lines:
        event = json.loads(line[6:]) if line.startswith("data: ") else {}
        item = event.get("item") or {}
        if event.get("type") == "response.output_item.done" and item.get("type") == "message":
            emit({"type": "item.completed", "item": {"type": "agent_message", "text": item["content"][0]["text"]}})
    emit({"type": "turn.completed", "usage": {}})
    """)

    File.write!(Path.join(tmp, "codex"), """
    #!/bin/sh
    exec python3 -I "#{script}" "#{Path.join(tmp, "model_request.json")}" "$@"
    """)
  end

  defp message(text) do
    %{
      "id" => "reply",
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    }
  end

  # The session's model requests in order: state, hold and settled credits.
  defp model_reservations(session_id) do
    Repo.query!(
      "SELECT state, credits, actual_credits FROM usage_reservations WHERE session_id = $1 AND sandbox_seconds = 0 ORDER BY inserted_at",
      [Ecto.UUID.dump!(session_id)]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  defp conn(scope) do
    token = Clay.Accounts.generate_user_session_token(scope.user)
    build_conn() |> init_test_session(%{}) |> Plug.Conn.put_session(:user_token, token)
  end

  defp exited?(os_pid, tries \\ 100) do
    case System.cmd("/bin/kill", ["-0", os_pid], stderr_to_stdout: true) do
      # sleep-ok: polls OS process exit after container shutdown
      {_, 0} when tries > 0 -> Process.sleep(50) && exited?(os_pid, tries - 1)
      {_, 0} -> false
      _ -> true
    end
  end

  defp await_attempt(ctx) do
    await_attempt_until(ctx, System.monotonic_time(:millisecond) + 10_000)
  end

  defp await_attempt_until(ctx, deadline) do
    case Repo.one(
           from a in Attempt, where: a.user_id == ^ctx.scope.user.id and is_nil(a.terminal_at)
         ) do
      %Attempt{} = attempt ->
        attempt

      nil ->
        receive do
          :attempt_changed -> await_attempt_until(ctx, deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            statuses =
              for %{"kind" => "status", "text" => text} <- Chat.history(ctx.project), do: text

            flunk("no open attempt; statuses: #{inspect(statuses)}")
        end
    end
  end

  defp commands(session_id) do
    {:ok, commands} = Clay.Runner.commands(Repo, session_id, 0)
    Enum.map(commands, &{&1["kind"], &1["payload"]})
  end

  defp written_at(session_id, kind) do
    Repo.one!(
      from e in "worker_events",
        where: e.session_id == type(^session_id, Ecto.UUID) and e.kind == ^kind,
        select: type(e.inserted_at, :utc_datetime_usec),
        limit: 1
    )
  end

  # Prints a thread, a shell call and a reply around writing main.scad, as
  # `codex exec --json` does, logging its arguments next to itself. A prompt
  # starting HOLD waits to be stopped.
  defp fake_codex(path) do
    File.write!(path, """
    #!/bin/sh
    echo "$1 $2 $3" >> "$(dirname "$0")/first/codex.log"
    if [ "$2" = "resume" ]; then thread="$3"; else thread=$(python3 -I -c 'import uuid; print(uuid.uuid4())'); fi
    echo '{"type":"thread.started","thread_id":"'"$thread"'"}'
    echo '{"type":"item.started","item":{"type":"command_execution","command":"cat box.scad"}}'
    for prompt; do :; done
    case "$prompt" in HOLD*) sleep 600 ;; esac
    printf 'cube(10);\\n' > box.scad
    echo '{"type":"item.completed","item":{"type":"agent_message","text":"Made a 10 mm cube."}}'
    echo '{"type":"turn.completed","usage":{}}'
    """)

    File.chmod!(path, 0o755)
    File.mkdir_p!(Path.join(Path.dirname(path), "first"))
  end

  # Writes a lid and a base with a scene naming them, then on a prompt
  # starting WIDEN widens the lid alone, and replies.
  defp parts_codex(path) do
    scene =
      Jason.encode!(%{
        "version" => 1,
        "objects" =>
          for id <- ~w(lid base) do
            %{
              "id" => id,
              "role" => "part",
              "source" => %{"type" => "scad", "file" => "#{id}.scad"}
            }
          end
      })

    File.write!(path, """
    #!/bin/sh
    echo '{"type":"thread.started","thread_id":"'"$(python3 -I -c 'import uuid; print(uuid.uuid4())')"'"}'
    for prompt; do :; done
    case "$prompt" in
      WIDEN*)
        printf 'cube([12, 10, 5]);\n' > lid.scad
        reply='Widened the lid.' ;;
      *)
        mkdir -p .clay
        printf '%s' '#{scene}' > .clay/scene.json
        printf 'cube([10, 10, 5]);\n' > lid.scad
        printf 'cube([10, 10, 2]);\n' > base.scad
        reply='Made a lid and a base.' ;;
    esac
    echo '{"type":"item.completed","item":{"type":"agent_message","text":"'"$reply"'"}}'
    echo '{"type":"turn.completed","usage":{}}'
    """)

    File.chmod!(path, 0o755)
  end

  @hook [
    ["new_part", %{"id" => "hook", "template" => "hook", "render" => false}],
    ["render", %{}]
  ]

  # Makes `calls`, `[name, arguments]` pairs, on the loopback with the URL and
  # token Codex gets, as code mode's nested tools do, then replies.
  defp mcp_codex(path, calls \\ @hook, reply \\ "Made a hook.") do
    File.write!(path, """
    #!/bin/sh
    for arg; do
      case "$arg" in mcp_servers.clay.url=*) url=${arg#mcp_servers.clay.url=}; url=${url#\\"}; url=${url%\\"} ;; esac
    done
    echo '{"type":"thread.started","thread_id":"'"$(python3 -I -c 'import uuid; print(uuid.uuid4())')"'"}'
    python3 -I -c 'import json, os, sys, urllib.request
    def call(name, arguments):
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}).encode()
        headers = {"Authorization": "Bearer " + os.environ["CLAY_MCP_TOKEN"], "Content-Type": "application/json"}
        result = json.load(urllib.request.urlopen(urllib.request.Request(sys.argv[1], body, headers), timeout=120))["result"]
        return {"isError": result["isError"], "text": result["content"][0]["text"]}
    print(json.dumps([call(name, arguments) for name, arguments in json.loads(sys.argv[2])]))' "$url" '#{Jason.encode!(calls)}' > "$(dirname "$0")/first/calls.json"
    echo '{"type":"item.started","item":{"type":"mcp_tool_call","tool":"render","arguments":{}}}'
    echo '{"type":"item.completed","item":{"type":"agent_message","text":"#{reply}"}}'
    echo '{"type":"turn.completed","usage":{}}'
    """)

    File.chmod!(path, 0o755)
  end

  # The gateway's TLS listener, and what the endpoint needs behind it.
  defp gateway(tmp) do
    for child <- [
          Clay.Gateway.Limits,
          Clay.Gateway.BootstrapAdmission,
          {Task.Supervisor, name: Clay.Gateway.StreamSupervisor},
          Clay.Gateway.TPMBudget,
          Clay.Gateway.Streams,
          {Clay.Gateway.Drain, name: Clay.Gateway.Drain},
          ClayGateway.Endpoint
        ],
        do: start_supervised!(child)

    Clay.TLSFixtures.gateway_listener(tmp)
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
