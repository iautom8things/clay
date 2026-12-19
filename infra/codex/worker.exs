alias Clay.Agent.Codex
alias Clay.Agent.Codex.Hosted

{:ok, _} = Application.ensure_all_started(:clay)

config = "/acceptance/config.json" |> File.read!() |> Jason.decode!()
project = %Clay.Project{slug: "box", dir: "/work/projects/box", main: "main.scad"}
File.mkdir_p!(project.dir)

# MCP mode serves Clay's tools on loopback, as the worker driver does
# (Clay.MCP.Loopback); otherwise Codex runs with Clay's MCP off.
mcp_off = %{"mcp_servers.clay.enabled" => false}
Application.put_env(:clay, :codex_config, if(config["mcp"], do: %{}, else: mcp_off))

credentials =
  if config["bootstrap"] do
    System.put_env("SSL_CERT_FILE", "/acceptance/ca.pem")

    {:ok, credentials} =
      Clay.Runner.Bootstrap.exchange(config["bootstrap_url"],
        transport_opts: [cacertfile: "/acceptance/ca.pem"]
      )

    nil = System.get_env("CLAY_BOOTSTRAP_TOKEN")
    credentials
  else
    credentials = %{"capability" => config["capability"], "session_id" => config["session_id"]}
    :ok = Clay.Runner.Worker.authenticate(credentials, config["gateway_url"])
    credentials
  end

loopback =
  if config["mcp"] do
    {:ok, loopback} =
      Clay.MCP.Loopback.start_link(
        key: Clay.Project.key(project),
        capability: credentials["capability"]
      )

    :ok = Clay.MCP.Loopback.open(loopback, project)
    loopback
  end

run = fn session ->
  {:ok, {exe, args, env}} = Codex.command(project, "Make a 10 mm cube in main.scad", session, [])
  {version, 0} = System.cmd(exe, ["--version"])
  true = String.trim(version) == "codex-cli " <> Hosted.version()

  {output, status} =
    Clay.Process.cmd("/bin/sh", ["-c", ~s(exec "$0" "$@" < /dev/null), exe | args],
      cd: project.dir,
      env: env,
      stderr: "/work/tmp/codex-stderr",
      timeout: to_timeout(minute: 3),
      address_space: :infinity
    )

  actions =
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, event} -> Codex.decode(event)
        _ -> []
      end
    end)

  %{
    "exit" => status,
    "session" =>
      Enum.find_value(actions, fn
        {:session, id} -> id
        _ -> nil
      end),
    "completed" => {:done, nil} in actions,
    "errors" => for({:done, error} <- actions, is_binary(error), do: error),
    "text" => for({:text, text} <- actions, do: text),
    "tools" => for({:tool, name, _summary} <- actions, do: name),
    "stderr" => File.read!("/work/tmp/codex-stderr")
  }
end

# This network namespace's listening TCP sockets (state 0A), as the kernel lists them.
listening = fn ->
  for file <- ~w(/proc/net/tcp /proc/net/tcp6),
      [_slot, local, _remote, "0A" | _] <-
        file |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&String.split/1),
      do: local
end

fresh = run.(nil)

report = %{
  "version" => Hosted.version(),
  "fresh" => fresh,
  "repo_started" => Process.whereis(Clay.Repo) != nil,
  "endpoint_started" => Process.whereis(ClayWeb.Endpoint) != nil,
  "loopback_port" => loopback && Clay.MCP.Loopback.port(loopback),
  "listening" => listening.()
}

File.write!("/work/report.json", Jason.encode!(report, pretty: true))

report =
  if config["checkpoint"] do
    true = fresh["completed"]
    "cube(10);\n" = File.read!(Path.join(project.dir, "main.scad"))
    {:ok, _} = Clay.Storage.Archive.pack(project.dir, "/work/checkpoint.tar.zst")
    File.rm_rf!(project.dir)
    :ok = Clay.Storage.Archive.unpack("/work/checkpoint.tar.zst", project.dir)
    resumed = run.(fresh["session"])
    true = resumed["completed"]

    credentials_saved =
      Path.wildcard(Path.join(Hosted.home(project), "**/*"))
      |> Enum.filter(&File.regular?/1)
      |> Enum.any?(&(File.read!(&1) =~ credentials["capability"]))

    Map.merge(report, %{
      "resumed" => resumed,
      "model" => File.read!(Path.join(project.dir, "main.scad")),
      "credentials_saved" => credentials_saved
    })
  else
    report
  end

# The registered shape has MCP on: a turn with it off must not get through.
report =
  if config["then_mcp_off"] do
    Application.put_env(:clay, :codex_config, mcp_off)
    Map.put(report, "mcp_off", run.(nil))
  else
    report
  end

File.write!("/work/report.json", Jason.encode!(report, pretty: true))
