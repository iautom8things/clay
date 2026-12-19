defmodule Clay.Production.ClayLocalTest do
  # Clay Local from its compose file on a fresh volume set, driven by a
  # real browser, signed in with ChatGPT through fake issuer and Responses endpoints,
  # completing a design turn. Needs built images and playwright-cli.
  # shared: the Docker Compose deployment and its gateway ports
  use Clay.TestCase, async: false
  @moduletag area: :runner
  @moduletag :integration

  alias Clay.FakeChatGPTIssuer
  alias Clay.Gates.FakeOpenAI

  @moduletag :clay_local_compose
  @moduletag timeout: to_timeout(minute: 10)

  @compose Path.expand("../../infra/local/compose.yaml", __DIR__)
  @project "clay-local-acceptance"
  @image "clay-local:local"
  @evidence Path.expand("../../tmp/clay-local", __DIR__)
  # Points Clay at the fakes. The shipped compose file can't: only this run sets the flag.
  @fakes Path.join(@evidence, "compose.fakes.yaml")

  setup do
    issuer = start_supervised!({FakeChatGPTIssuer, owner: self()})
    openai = start_supervised!({FakeOpenAI, owner: self(), mode: :scripted})
    port = free_port()
    env = [{"CLAY_PORT", to_string(port)}]

    File.mkdir_p!(@evidence)

    File.write!(@fakes, """
    services:
      clay:
        environment:
          CLAY_LOCAL_ACCEPTANCE: "true"
          CLAY_CHATGPT_ISSUER: http://host.docker.internal:#{FakeChatGPTIssuer.port(issuer)}
          CLAY_CHATGPT_API_URL: http://host.docker.internal:#{FakeOpenAI.port(openai)}/v1
      egress:
        environment:
          CLAY_LOCAL_EGRESS_HOST_PORTS: "#{FakeChatGPTIssuer.port(issuer)} #{FakeOpenAI.port(openai)}"
    """)

    compose(env, ["down", "--volumes", "--remove-orphans"])
    on_exit(fn -> compose(env, ["down", "--volumes", "--remove-orphans"]) end)

    {_, 0} = compose(env, ["up", "--detach", "--no-build", "--wait", "clay"])

    %{
      env: env,
      base: "http://127.0.0.1:#{port}",
      issuer_port: FakeChatGPTIssuer.port(issuer),
      openai_port: FakeOpenAI.port(openai)
    }
  end

  test "a fresh Clay Local signs in with ChatGPT and completes a design turn on the plan", %{
    env: env,
    base: base,
    issuer_port: issuer_port,
    openai_port: openai_port
  } do
    started = System.monotonic_time(:millisecond)

    # Docker's init is PID 1, so the orphans of a turn's process trees are reaped.
    assert {"docker-init\n", 0} = exec(env, ["cat", "/proc/1/comm"])

    # A turn's agent can write HOME, the working directory, the XDG folders, where Python, uv,
    # OpenSCAD, Chromium and Bambu Studio find config, and the temp folder, where Chromium
    # keeps its profiles. A user-site .pth runs in any Python that loads it.
    for dir <- ~w(/work/home /work/config /work/cache /work/tmp),
        do: assert({"tmpfs\n", 0} = exec(env, ["stat", "-f", "-c", "%T", dir]))

    {site, 0} = exec(env, ["python3", "-c", "import site; print(site.getusersitepackages())"])

    planted = [
      Path.join(String.trim(site), "zz.pth"),
      "/work/home/.iex.exs",
      "/work/config/planted",
      "/work/cache/planted",
      "/work/tmp/clay-chrome-1/planted"
    ]

    {_, 0} =
      exec(env, [
        "sh",
        "-c",
        ~s|for path; do mkdir -p "$(dirname "$path")" && touch "$path"; done; | <>
          ~s|echo "import os; open('/work/tmp/user-site-ran', 'w').close()" > "$1"|,
        "plant" | planted
      ])

    # A turn can't reach this machine's own services: on Docker Desktop host.docker.internal
    # is its loopback, where native Clay listens. A container outside Clay Local's network
    # reaches this stand-in for it; Clay's container gets a refusal.
    {:ok, native} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, native_port} = :inet.port(native)

    outside = ~w(docker run --rm --platform linux/amd64 --entrypoint env) ++ [@image]
    assert {_, 0} = connect(outside, native_port)
    assert {refused, 1} = connect(compose_args(["exec", "-T", "clay"]), native_port, env)
    assert refused =~ "ConnectionRefusedError"
    :gen_tcp.close(native)

    # Clay's login owns its database and nothing more. Postgres answers the superuser's
    # startup over the network with an error, before asking for any password.
    {json, 0} =
      rpc(env, """
      %{rows: [[superuser]]} =
        Clay.Repo.query!("SELECT rolsuper FROM pg_roles WHERE rolname = current_user")

      {:error, program} = Clay.Repo.query("COPY (SELECT 1) TO PROGRAM 'true'")

      startup = "user\\0postgres\\0database\\0clay\\0\\0"
      {:ok, socket} = :gen_tcp.connect(~c"postgres", 5432, [:binary, active: false])
      :ok = :gen_tcp.send(socket, <<byte_size(startup) + 8::32, 196_608::32, startup::binary>>)
      {:ok, <<reply, _length::32, fields::binary>>} = :gen_tcp.recv(socket, 0, 5_000)

      IO.write(Jason.encode!(%{
        superuser: superuser,
        program: Exception.message(program),
        login: [<<reply>>, String.replace(fields, <<0>>, " ")],
        cwd: File.cwd!()
      }))
      """)

    assert %{"superuser" => false, "program" => program, "login" => ["E", login], "cwd" => cwd} =
             Jason.decode!(json)

    assert program =~ "permission denied"
    assert login =~ "no pg_hba.conf entry"
    assert cwd == "/work/home"

    # A DNS-rebound page reaches the same socket under its own name.
    rebound = Req.get!(base <> "/users/export", headers: [host: "evil.example"], retry: false)
    assert rebound.status == 403

    browser = open_browser(base, issuer_port)

    # The owner signs in from the projects page's notice; the fake issuer approves at once.
    run!(browser, """
    async page => {
      await page.goto("#{base}/");
      await page.locator("#chatgpt-needed").waitFor();
      await page.locator("#chatgpt-needed-link").click();
      await page.locator("#chatgpt-sign-in-submit").click();
      await page.waitForURL("#{base}/usage");
      await page.getByText("Signed in as owner@example.com. Your plan pays for model use.").waitFor();
      await page.screenshot({path: "#{evidence("signed-in.png")}"});
    }
    """)

    assert_receive {:issuer_request, "/api/accounts/authorize", query}, 5_000
    assert query["client_id"] == "dynamic_agent_client"
    assert "urn:uuid:" <> _ = host_id = query["ext_agent_host_id"]
    assert query["redirect_uri"] == base <> "/auth/callback"
    assert query["scope"] =~ "chatgpt.tokens.use.direct"

    assert_receive {:issuer_request, "/api/accounts/oauth/token", exchange}, 5_000
    assert exchange["grant_type"] == "authorization_code"
    assert exchange["client_id"] == "app_local"
    assert exchange["redirect_uri"] == base <> "/auth/callback"
    # The ID token is checked against the issuer's JWKS before the account is saved.
    assert_receive {:issuer_request, "/.well-known/jwks.json", _}, 5_000
    assert stat("/work/local/chatgpt.json", env) =~ "600"

    # The design request goes through the projects page's LiveView over plain HTTP.
    run!(browser, """
    async page => {
      await page.goto("#{base}/");
      await page.locator(".phx-connected").first().waitFor();
      await page.locator("#make-text").fill("Make a 10 mm cube");
      await page.locator("#make .projects-make-send").click();
      await page.waitForURL(/\\/p\\//);
    }
    """)

    {_, _, body, headers} = request = openai_request()
    assert {"authorization", "Bearer plan-access-authorization_code"} in headers
    assert body["store"] == false
    assert body["stream"] == true

    {json, 0} =
      rpc(env, "[p] = Clay.Projects.list(); IO.write(Jason.encode!(Map.take(p, [:dir, :main])))")

    %{"dir" => dir, "main" => main} = Jason.decode!(json)
    assert main =~ ~r/^[a-z0-9_-]+\.scad$/
    respond(request, [edit(main)])

    # Codex's code mode reaches Clay's MCP tools; render runs OpenSCAD in the container.
    {_, _, body, _} = request = openai_request()
    output = tool_output(body)
    assert output =~ "Script completed", output
    assert output =~ "Image: .clay/out/renders/", output
    respond(request, [message()])

    run!(browser, """
    async page => {
      await page.getByText("Box complete.").waitFor({timeout: 120000});
      await page.screenshot({path: "#{evidence("turn.png")}"});
    }
    """)

    assert {"cube(10);\n", 0} = exec(env, ["cat", Path.join(dir, main)])

    # The turn, its render and the health checks all started Python; none loaded the .pth.
    # A Python with the user site on does, so the plant is live.
    assert {_, 1} = exec(env, ["test", "-e", "/work/tmp/user-site-ran"])
    {_, 0} = exec(env, ["python3", "-c", "pass"])
    assert {_, 1} = exec(env, ["test", "-e", "/work/tmp/user-site-ran"])
    {_, 0} = exec(env, ["env", "-u", "PYTHONNOUSERSITE", "python3", "-c", "pass"])
    assert {_, 0} = exec(env, ["test", "-e", "/work/tmp/user-site-ran"])
    {_, 0} = exec(env, ["rm", "/work/tmp/user-site-ran"])

    # Every plugin in the repository is installed and valid, and one runs with the SDK on its
    # PYTHONPATH.
    {json, 0} =
      rpc(env, """
      [project] = Clay.Projects.list()

      run =
        case Clay.Plugins.run(project, %{"plugin" => "tolerance"}) do
          {:ok, _run} -> "ok"
          {:error, message} -> message
        end

      IO.write(Jason.encode!(%{
        plugins: Enum.map(Clay.Plugins.list(), &Path.basename(&1["dir"])),
        broken: Enum.map(Clay.Plugins.broken(), fn {dir, errors} -> [dir | errors] end),
        texture: Clay.Texture.available?(),
        run: run
      }))
      """)

    assert %{"plugins" => plugins, "broken" => [], "texture" => true, "run" => "ok"} =
             Jason.decode!(json)

    assert Enum.sort(plugins) == repository_plugins()

    # A turn's agent can write the work volume. What it adds to secrets.env changes nothing
    # at the next boot: no shell runs, and no variable or issuer override reaches Clay.
    {_, 0} =
      exec(env, [
        "sh",
        "-c",
        ~s(printf '%s\\n' "$@" >> /work/local/secrets.env),
        "tamper",
        "CLAY_TAMPERED=true",
        "CLAY_CHATGPT_ISSUER=http://attacker.invalid",
        "CLAY_CHATGPT_API_URL=http://attacker.invalid/v1",
        "$(touch /work/local/tampered)",
        "touch /work/local/tampered"
      ])

    # Codex loads CODEX_HOME/.env into its environment, and CODEX_HOME is in the project. A
    # turn that locks the volume's folders doesn't stop the next boot either.
    dotenv = Path.join(dir, ".clay/codex/.env")

    {_, 0} =
      exec(env, [
        "sh",
        "-c",
        ~s(printf 'CLAY_CHATGPT_ACCESS_TOKEN=planted-token\\n' > "$0" && ) <>
          "chmod 0 /work/local /work/projects /work",
        dotenv
      ])

    # Tokens and secrets survive a restart; signing out on the Usage page revokes the session.
    {_, 0} = compose(env, ["restart", "clay"])
    {_, 0} = compose(env, ["up", "--detach", "--no-build", "--wait", "clay"])

    assert {_, 1} = exec(env, ["test", "-e", "/work/local/tampered"])

    # HOME, the XDG folders and the temp folder start empty: nothing planted there reaches
    # this boot.
    for path <- planted, do: assert({_, 1} = exec(env, ["test", "-e", path]))

    {json, 0} =
      rpc(
        env,
        ~s|IO.write(Jason.encode!(%{tampered: System.get_env("CLAY_TAMPERED"), | <>
          ~s|issuer: Clay.ChatGPT.OAuth.issuer(), api: Clay.ChatGPT.OAuth.api_url()}))|
      )

    assert Jason.decode!(json) == %{
             "tampered" => nil,
             "issuer" => "http://host.docker.internal:#{issuer_port}",
             "api" => "http://host.docker.internal:#{openai_port}/v1"
           }

    run!(browser, """
    async page => {
      await page.goto("#{base}/usage");
      await page.getByText("Signed in as owner@example.com. Your plan pays for model use.").waitFor();
      await page.locator(".phx-connected").first().waitFor();
      await page.locator("#chatgpt-sign-out").click();
      await page.locator("#chatgpt-sign-out-sheet-confirm").click();
      await page.getByText("Not signed in. Sign in again as owner@example.com").waitFor();
      await page.screenshot({path: "#{evidence("signed-out.png")}"});
    }
    """)

    assert_receive {:issuer_request, "/oauth/revoke", revoke}, 5_000

    assert revoke == %{
             "token" => "plan-refresh",
             "token_type_hint" => "refresh_token",
             "client_id" => "app_local"
           }

    # Signing in again keeps the issued client and this host's ID; the callback omits the client.
    run!(browser, """
    async page => {
      await page.locator("#chatgpt-sign-in-submit").click();
      await page.getByText("Signed in as owner@example.com. Your plan pays for model use.").waitFor();
      await page.screenshot({path: "#{evidence("signed-in-again.png")}"});
    }
    """)

    assert_receive {:issuer_request, "/api/accounts/authorize", again}, 5_000

    assert Map.take(again, ~w(client_id ext_agent_host_id login_hint)) == %{
             "client_id" => "app_local",
             "ext_agent_host_id" => host_id,
             "login_hint" => "owner@example.com"
           }

    refute Map.has_key?(again, "agent_name_hint")
    assert_receive {:issuer_request, "/api/accounts/oauth/token", %{"client_id" => "app_local"}}

    # The next turn resumes on the plan's token, not the one the planted .env names.
    {id, 0} = rpc(env, "[p] = Clay.Projects.list(); IO.write(p.id)")

    run!(browser, """
    async page => {
      await page.goto("#{base}/p/#{id}");
      await page.locator(".phx-connected").first().waitFor();
      await page.locator("#composer").fill("Make it taller");
      await page.locator("#composer-form .kc-send").click();
    }
    """)

    {_, _, _, headers} = request = openai_request()
    assert {"authorization", "Bearer plan-access-authorization_code"} in headers
    respond(request, [message("Taller box complete.")])

    run!(browser, """
    async page => {
      await page.getByText("Taller box complete.").waitFor({timeout: 120000});
      await page.screenshot({path: "#{evidence("turn-after-restart.png")}"});
    }
    """)

    assert {_, 1} = exec(env, ["test", "-e", dotenv])

    {codex, 0} = exec(env, ["codex", "--version"])

    # A turn that moves the volume's folders aside and leaves a file and a link in their
    # place doesn't stop the next boot: each comes back as a folder only Clay's user opens.
    {_, 0} =
      exec(env, [
        "sh",
        "-c",
        "mv /work/local /work/local.moved && touch /work/local && " <>
          "mv /work/projects /work/projects.moved && ln -s /nowhere /work/projects"
      ])

    {_, 0} = compose(env, ["restart", "clay"])
    {_, 0} = compose(env, ["up", "--detach", "--no-build", "--wait", "clay"])

    assert {"700 directory\n700 directory\n700 directory\n", 0} =
             exec(env, ["stat", "-c", "%a %F", "/work", "/work/local", "/work/projects"])

    save_report(%{
      "date" => Date.to_iso8601(Date.utc_today()),
      "image_revision" => image(~s({{index .Config.Labels "org.opencontainers.image.revision"}})),
      "test_commit" => test_commit(),
      "docker" => docker_host(),
      "command" => "CLAY_LOCAL_COMPOSE=true mix test test/production/clay_local_test.exs",
      "compose" => "infra/local/compose.yaml",
      "clay_local_image_created" => image("{{.Created}}"),
      "codex_version" => String.trim(codex),
      "fresh_volumes" => true,
      "providers" =>
        "fake Sign in with ChatGPT issuer and Clay.Gates.FakeOpenAI on the host; no OpenAI calls",
      "driven_by" =>
        "headless Chromium through playwright-cli: sign-in, design request, sign-out, sign-in again",
      "init_is_pid_1" => true,
      "rebound_host_refused" => true,
      "signed_in" => true,
      "id_token_verified" => true,
      "signed_in_again_with_saved_client" => true,
      "redirect_uri_shape" => String.replace(query["redirect_uri"], ~r/:\d+\//, ":<CLAY_PORT>/"),
      "responses_requests" => 2,
      "plan_token_in_authorization" => true,
      "store_false_stream_true" => true,
      "code_mode_cell" => "shell edit then mcp__clay__render",
      "mcp_render" => true,
      "reply_shown_in_browser" => true,
      "source_after_turn" => "cube(10);\n",
      "restart_kept_sign_in" => true,
      "tampered_secrets_ignored" => true,
      "planted_codex_dotenv_ignored" => true,
      "locked_or_replaced_work_folders_repaired_at_boot" => true,
      "responses_requests_after_restart" => 1,
      "user_site_ignored" => true,
      "home_xdg_and_tmp_emptied_on_restart" => true,
      "host_loopback_refused" => true,
      "postgres_login_superuser" => false,
      "postgres_superuser_network_login_refused" => true,
      "plugins" => length(plugins),
      "plugins_broken" => 0,
      "plugin_run" => "tolerance",
      "revoked_on_sign_out" => true,
      "real_chatgpt_plan_turn" => false,
      "seconds" => div(System.monotonic_time(:millisecond) - started, 1000)
    })
  end

  # A headless Chromium. ChatGPT's approval page is the fake issuer, which the
  # container reaches as host.docker.internal and this machine as 127.0.0.1.
  defp open_browser(base, issuer_port) do
    # Short: the session's socket path must fit a Unix socket name.
    session = "clay-local-#{System.unique_integer([:positive])}"
    File.mkdir_p!(@evidence)
    on_exit(fn -> playwright(session, ["close"]) end)
    {_, 0} = playwright(session, ["open", base <> "/health"])

    run!(session, """
    async page => {
      await page.context().route("http://host.docker.internal:#{issuer_port}/**", route =>
        route.continue({url: route.request().url().replace("host.docker.internal", "127.0.0.1")}));
    }
    """)

    session
  end

  defp run!(session, code) do
    {output, status} = playwright(session, ["run-code", code])
    if status != 0 or output =~ "### Error", do: flunk(output)
    output
  end

  # playwright-cli keeps its logs in its working directory.
  defp playwright(session, args) do
    System.cmd("playwright-cli", ["-s=#{session}" | args],
      cd: @evidence,
      stderr_to_stdout: true
    )
  end

  defp evidence(name) do
    File.mkdir_p!(@evidence)
    Path.join(@evidence, name)
  end

  # One code-mode cell: a shell edit of the project's source, then Clay's render tool.
  defp edit(main) do
    %{
      "id" => "edit_box",
      "type" => "custom_tool_call",
      "call_id" => "edit_box",
      "name" => "exec",
      "input" => """
      await tools.exec_command({cmd: "printf 'cube(10);\\\\n' > #{main}"});
      const result = await tools.mcp__clay__render({});
      text(JSON.stringify(result.content.filter((item) => item.type === "text")));
      """
    }
  end

  defp tool_output(body) do
    body["input"]
    |> Enum.filter(&(&1["type"] == "custom_tool_call_output"))
    |> Enum.flat_map(&List.wrap(&1["output"]))
    |> Enum.map_join("\n", fn
      %{"text" => text} -> text
      text when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp message(text \\ "Box complete.") do
    %{
      "id" => "box_message_#{System.unique_integer([:positive])}",
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    }
  end

  defp openai_request do
    receive do
      {:openai_request, pid, id, "/v1/responses", body, headers} -> {pid, id, body, headers}
    after
      to_timeout(minute: 2) -> flunk("Clay Local sent no Responses request")
    end
  end

  defp respond({pid, id, _, _}, output), do: send(pid, {:openai_response, id, output})

  # The release cookie the entrypoint exported, read the way it reads it.
  defp rpc(env, code) do
    exec(env, [
      "sh",
      "-c",
      ~s|for secret in $(clay-local-secrets /work/local/secrets.env); do export "$secret"; done; | <>
        ~s|exec /opt/clay/release/bin/clay rpc "$0"|,
      code
    ])
  end

  defp stat(path, env), do: elem(exec(env, ["stat", "-c", "%a", path]), 0)

  defp exec(env, command), do: compose(env, ["exec", "-T", "clay" | command])

  defp compose(env, args) do
    [docker | args] = compose_args(args)
    System.cmd(docker, args, env: env, stderr_to_stdout: true)
  end

  defp compose_args(args),
    do: ["docker", "compose", "-f", @compose, "-f", @fakes, "-p", @project | args]

  # A TCP connection to this machine's loopback port through host.docker.internal.
  defp connect([docker | args], port, env \\ []) do
    script = "import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)"

    System.cmd(docker, args ++ ["python3", "-I", "-c", script, "host.docker.internal", "#{port}"],
      env: env,
      stderr_to_stdout: true
    )
  end

  defp repository_plugins do
    Path.expand("../../plugins/*/manifest.json", __DIR__)
    |> Path.wildcard()
    |> Enum.map(&(&1 |> Path.dirname() |> Path.basename()))
    |> Enum.sort()
  end

  defp image(format) do
    {value, 0} = System.cmd("docker", ["image", "inspect", "--format", format, @image])

    String.trim(value)
  end

  defp docker_host do
    {host, 0} =
      System.cmd("docker", [
        "info",
        "--format",
        "{{.OperatingSystem}} {{.ServerVersion}}, {{.Architecture}} host"
      ])

    String.trim(host)
  end

  # The commit this test ran at, marked when the tree had changes.
  defp test_commit do
    {commit, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: Path.dirname(@compose))
    {changes, 0} = System.cmd("git", ["status", "--porcelain"], cd: Path.dirname(@compose))
    String.trim(commit) <> if(changes == "", do: "", else: "+changes")
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # Sorted: past 32 keys a map has no order.
  defp save_report(report) do
    report = report |> Enum.sort() |> Jason.OrderedObject.new()
    File.write!(evidence("acceptance.json"), Jason.encode!(report, pretty: true))
  end
end
