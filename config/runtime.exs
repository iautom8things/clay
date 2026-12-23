import Config

# Clay Local: the release on its owner's machine.
local? = System.get_env("CLAY_LOCAL") == "true"

config :clay, :local, local?

# The packaged release runs only as Clay Local.
if config_env() == :prod and not local?, do: raise("The release needs CLAY_LOCAL=true")

config :clay, Clay.Repo,
  parameters: [
    log_error_verbosity: "terse",
    log_parameter_max_length: "0",
    log_parameter_max_length_on_error: "0"
  ]

# A linked git worktree (.git is a file there) gets its own databases, and in
# dev an empty workspace, so a branch never migrates the main checkout's
# clay_dev, shares another checkout's test database or edits real projects.
worktree =
  if config_env() in [:dev, :test] and File.regular?(".git") do
    File.cwd!()
    |> Path.basename()
    |> String.replace_prefix("clay-", "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.slice(0, 30)
  end

database = fn name -> if worktree, do: "#{name}_#{worktree}", else: name end

antigravity_root =
  System.get_env("CLAY_ANTIGRAVITY_ROOT") ||
    if(worktree && config_env() == :dev, do: Path.expand("tmp/antigravity"))

if antigravity_root do
  config :clay, :antigravity, root: Path.expand(antigravity_root)
end

if worktree && config_env() == :dev && is_nil(System.get_env("CLAY_WORKSPACE")) do
  workspace = Path.expand("tmp/workspace")
  File.mkdir_p!(workspace)
  config :clay, :workspace, workspace
end

case config_env() do
  :dev ->
    config :clay, Clay.Repo,
      url:
        System.get_env(
          "DATABASE_URL",
          "ecto://postgres:postgres@localhost:5433/#{database.("clay_dev")}"
        )

  # Clay Local's database is a container on the same private Docker network.
  :prod ->
    config :clay, Clay.Repo,
      url: System.fetch_env!("DATABASE_URL"),
      pool_size: String.to_integer(System.get_env("POOL_SIZE", "10"))

  :test ->
    url =
      System.get_env(
        "TEST_DATABASE_URL",
        "ecto://postgres:postgres@localhost:5433/#{database.("clay_test")}"
      )
      |> URI.parse()

    url = %{url | path: url.path <> System.get_env("MIX_TEST_PARTITION", "")}
    config :clay, Clay.Repo, url: URI.to_string(url)
end

for {key, variable} <- [
      workspace: "CLAY_WORKSPACE",
      bundled_plugins_dir: "CLAY_BUNDLED_PLUGINS_DIR",
      py_project: "CLAY_PY_PROJECT",
      export_dir: "CLAY_EXPORT_DIR",
      chrome: "CLAY_CHROME",
      bambu_cli: "CLAY_BAMBU_CLI",
      bambu_profiles_root: "CLAY_BAMBU_PROFILES_ROOT",
      bambu_version: "CLAY_BAMBU_VERSION"
    ] do
  if value = System.get_env(variable) do
    config :clay, key, if(value == "", do: nil, else: value)
  end
end

if config_env() == :prod or System.get_env("PHX_SERVER") not in [nil, "false"] do
  config :clay, ClayWeb.Endpoint, server: true
end

{:ok, bind_ip} =
  :inet.parse_address(String.to_charlist(System.get_env("CLAY_BIND_IP", "127.0.0.1")))

config :clay, ClayWeb.Endpoint,
  http: [ip: bind_ip, port: String.to_integer(System.get_env("PORT", "4747"))]

# Jev offers a template before the first agent turn. Off until measured.
config :clay, :template_router, jev: [api_key: System.get_env("OPENROUTER_API_KEY")]

case System.get_env("CLAY_TEMPLATE_ROUTER") do
  nil ->
    :ok

  value when value in ~w(true false) ->
    threshold =
      case Float.parse(System.get_env("CLAY_TEMPLATE_ROUTER_THRESHOLD", "0.8")) do
        {threshold, ""} when threshold >= 0 and threshold <= 1 -> threshold
        _ -> raise "CLAY_TEMPLATE_ROUTER_THRESHOLD must be a number from 0 to 1"
      end

    config :clay, :template_router, enabled: value == "true", threshold: threshold

  _ ->
    raise "CLAY_TEMPLATE_ROUTER must be true or false"
end

if System.get_env("CLAY_MCP_TOKEN") do
  token = System.fetch_env!("CLAY_MCP_TOKEN")
  config :clay, :mcp_token, token
end

for {env, key} <- [{"CLAY_MCP_HOSTS", :mcp_hosts}, {"CLAY_MCP_ORIGINS", :mcp_origins}] do
  if value = System.get_env(env) do
    config :clay, key, String.split(value, ",", trim: true) |> Enum.map(&String.trim/1)
  end
end

if local? do
  url = URI.parse(System.get_env("CLAY_LOCAL_URL", "http://127.0.0.1:4747"))

  # It is also Sign in with ChatGPT's redirect URI, which must name 127.0.0.1, never localhost.
  if url.scheme != "http" or url.host != "127.0.0.1" or url.path not in [nil, "", "/"] or
       url.query != nil or url.userinfo != nil do
    raise "CLAY_LOCAL_URL must be http://127.0.0.1:<port>, like http://127.0.0.1:4747"
  end

  origins = for host <- ["127.0.0.1", "localhost"], do: "http://#{host}:#{url.port}"

  config :clay,
    local_owner: true,
    agent_backends: ["codex"],
    mail_from: "clay@localhost"

  # Clay reads plugins_dir, whose compile-time default is the build tree's.
  config :clay, :plugins_dir, System.fetch_env!("CLAY_BUNDLED_PLUGINS_DIR")

  config :clay, Clay.Mailer, adapter: Swoosh.Adapters.Local

  config :clay, ClayWeb.Endpoint,
    url: [scheme: "http", host: url.host, port: url.port],
    check_origin: origins,
    secret_key_base: System.fetch_env!("SECRET_KEY_BASE")

  # The issuer and API URLs decide where the plan's tokens go, so only the local
  # acceptance run, which sets CLAY_LOCAL_ACCEPTANCE=true, points them at its fakes.
  variables =
    [model: "CLAY_CHATGPT_MODEL"] ++
      if System.get_env("CLAY_LOCAL_ACCEPTANCE") == "true",
        do: [issuer: "CLAY_CHATGPT_ISSUER", api_url: "CLAY_CHATGPT_API_URL"],
        else: []

  overrides =
    for {key, variable} <- variables,
        value = System.get_env(variable),
        value not in [nil, ""],
        do: {key, value}

  config :clay,
         :chatgpt,
         [file: System.get_env("CLAY_CHATGPT_FILE", "/work/local/chatgpt.json")] ++ overrides
end
