import Config

if encoded_key = System.get_env("CLAY_SESSION_SIGNING_KEY") do
  case Base.decode64(encoded_key) do
    {:ok, key} when byte_size(key) == 32 ->
      config :clay, :session_signing_key, key

    _ ->
      raise "CLAY_SESSION_SIGNING_KEY must be Base64-encoded 32 random bytes"
  end
end

role =
  case System.get_env("CLAY_ROLE", "control") do
    "control" -> :control
    "gateway" -> :gateway
    "worker" -> :worker
    _ -> raise "CLAY_ROLE must be control, gateway, or worker"
  end

# Clay Local: the release on its owner's machine.
local? = System.get_env("CLAY_LOCAL") == "true"

if local? and (role != :control or System.get_env("CLAY_HOSTED") == "true") do
  raise "CLAY_LOCAL runs only the control role, with CLAY_HOSTED unset or false"
end

config :clay, :role, role
config :clay, :local, local?

if role == :worker do
  # The session launcher's task environment starts the turn driver (Clay.Runner.Driver).
  if gateway_url = System.get_env("CLAY_GATEWAY_URL") do
    config :clay, Clay.Runner.Driver,
      gateway_url: gateway_url,
      ca_pem: System.get_env("CLAY_GATEWAY_CA_PEM")
  end
end

# Each command Clay runs gets this virtual-memory cap (Clay.Process); the
# design image sets it below its 2 TiB release limit (infra/worker-images).
if address_space = System.get_env("CLAY_COMMAND_ADDRESS_SPACE") do
  case Integer.parse(address_space) do
    {bytes, ""} when bytes > 0 -> config :clay, :command_address_space, bytes
    _ -> raise "CLAY_COMMAND_ADDRESS_SPACE must be a positive byte count"
  end
end

config :clay, :ecto_repos, if(role == :control, do: [Clay.Repo], else: [])
hosted = not local? and (config_env() == :prod or System.get_env("CLAY_HOSTED") == "true")
config :clay, :hosted, hosted

download_origin = System.get_env("CLAY_DOWNLOAD_ORIGIN")

if role == :control and download_origin do
  uri = URI.parse(download_origin)
  normalize_host = fn host -> host |> String.downcase() |> String.trim_trailing(".") end
  app_host = normalize_host.(System.get_env("PHX_HOST", "example.com"))

  valid? =
    uri.scheme == "https" and is_binary(uri.host) and uri.host != "" and
      normalize_host.(uri.host) != app_host and
      uri.userinfo == nil and uri.path in [nil, "", "/"] and uri.query == nil and
      uri.fragment == nil

  if not valid?, do: raise("CLAY_DOWNLOAD_ORIGIN must be an HTTPS origin on a separate host")
  uri = %{uri | host: normalize_host.(uri.host), path: nil}
  config :clay, :download_origin, URI.to_string(uri)

  port = String.to_integer(System.get_env("CLAY_DOWNLOAD_PORT", "4748"))

  if port == String.to_integer(System.get_env("PORT", "4747")) or port not in 1024..65535 do
    raise "CLAY_DOWNLOAD_PORT must be a distinct port from 1024 through 65535"
  end

  config :clay, ClayWeb.DownloadEndpoint,
    server: config_env() != :test or System.get_env("PHX_SERVER") == "true",
    http: [ip: {127, 0, 0, 1}, port: port],
    url: [scheme: "https", host: uri.host, port: uri.port],
    secret_key_base: System.get_env("SECRET_KEY_BASE")
end

if role == :control and System.get_env("CLAY_SANDBOX_CONFIG_FILE") do
  sandbox =
    try do
      data = System.fetch_env!("CLAY_SANDBOX_CONFIG_FILE") |> File.read!() |> Jason.decode!()

      adapter =
        case data["adapter"] do
          "ecs" -> :ecs
          "docker" -> :docker
        end

      profiles =
        for {kind, key} <- [{:design, "design"}, {:export, "export"}], into: %{} do
          profile = Map.fetch!(data["profiles"], key)

          {kind,
           %{
             image: Map.fetch!(profile, "image"),
             image_digest: Map.fetch!(profile, "image_digest"),
             task_definition: profile["task_definition"],
             container: profile["container"],
             command: profile["command"],
             network: profile["network"],
             gateway_url: profile["gateway_url"],
             gateway_ca_pem: profile["gateway_ca_pem"]
           }}
        end

      region = System.get_env("AWS_REGION", "us-east-1")

      endpoint =
        data["endpoint"] ||
          if(adapter == :ecs, do: "https://ecs.#{region}.amazonaws.com", else: "http://localhost")

      local? = URI.parse(endpoint).host in ["localhost", "127.0.0.1", "::1"]

      # The cluster is in the sandbox account: control signs ECS with the launch
      # role (Terraform's launcher.role_arn), assumed with its instance role.
      signing =
        if adapter == :ecs and not local? do
          role_arn = Map.fetch!(data, "role_arn")
          true = Regex.match?(~r/\Aarn:aws:iam::\d{12}:role\/[\w+=,.@\/-]+\z/, role_arn)
          [service: :ecs, region: region, credentials: {:assume_role, role_arn}]
        end

      %{
        adapter: adapter,
        endpoint: endpoint,
        profiles: profiles,
        signing: signing,
        unix_socket: data["unix_socket"],
        cluster: data["cluster"],
        subnets: data["subnets"],
        security_groups: data["security_groups"]
      }
    rescue
      _ -> raise "Invalid sandbox configuration or missing launch credentials"
    end

  config :clay, :sandbox, sandbox

  # It assumes the role with the instance role's keys, which only AWS control
  # reads (below).
  if sandbox.signing do
    config :clay, Clay.AWS.AssumedRole, region: sandbox.signing[:region]
  end
end

if role == :control do
  config :clay, Clay.Repo,
    parameters: [
      log_error_verbosity: "terse",
      log_parameter_max_length: "0",
      log_parameter_max_length_on_error: "0"
    ]
end

# On AWS, control signs BYO KMS, SES and S3 with its EC2 instance role's rotating
# keys (Clay.AWS.InstanceRole), and ECS with the launch role it assumes with them,
# and never reads AWS keys from its environment. MinIO, Clay Local and development use them.
aws_control? = config_env() == :prod and role == :control and not local?

s3_instance_role? =
  config_env() == :prod and role == :control and is_nil(System.get_env("CLAY_STORAGE_ENDPOINT"))

s3_credentials = fn ->
  if s3_instance_role? do
    %{credentials: :instance_role}
  else
    %{
      access_key_id: System.fetch_env!("AWS_ACCESS_KEY_ID"),
      secret_access_key: System.fetch_env!("AWS_SECRET_ACCESS_KEY"),
      session_token: System.get_env("AWS_SESSION_TOKEN")
    }
  end
end

if role == :control and System.get_env("CLAY_UPLOAD_BUCKET") do
  bucket = System.fetch_env!("CLAY_UPLOAD_BUCKET")

  config :clay,
         :upload_s3,
         Map.merge(%{bucket: bucket, region: System.fetch_env!("AWS_REGION")}, s3_credentials.())
end

if role != :gateway and System.get_env("CLAY_PROJECT_BUCKET") do
  bucket = System.fetch_env!("CLAY_PROJECT_BUCKET")

  config :clay,
         :project_storage,
         {Clay.Storage.S3,
          Map.merge(
            %{
              bucket: bucket,
              region: System.fetch_env!("AWS_REGION"),
              kms_key_id: System.get_env("CLAY_PROJECT_KMS_KEY_ID"),
              endpoint: System.get_env("CLAY_STORAGE_ENDPOINT")
            },
            s3_credentials.()
          )}
end

if aws_control? or
     (s3_instance_role? and
        (System.get_env("CLAY_UPLOAD_BUCKET") || System.get_env("CLAY_PROJECT_BUCKET"))) do
  config :clay, Clay.AWS.InstanceRole, []
end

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

case {config_env(), role} do
  {_, :worker} ->
    :ok

  {env, :control} when env == :dev ->
    config :clay, Clay.Repo,
      url:
        System.get_env(
          "DATABASE_URL",
          "ecto://postgres:postgres@localhost:5433/#{database.("clay_dev")}"
        )

  # Clay Local's database is a container on the same private Docker network.
  {:prod, :control} when local? ->
    config :clay, Clay.Repo,
      url: System.fetch_env!("DATABASE_URL"),
      pool_size: String.to_integer(System.get_env("POOL_SIZE", "10"))

  {:test, :control} ->
    url =
      System.get_env(
        "TEST_DATABASE_URL",
        "ecto://postgres:postgres@localhost:5433/#{database.("clay_test")}"
      )
      |> URI.parse()

    url = %{url | path: url.path <> System.get_env("MIX_TEST_PARTITION", "")}
    config :clay, Clay.Repo, url: URI.to_string(url)
    # The gateway login is cluster-wide; one per test database keeps concurrent runs apart.
    config :clay, :gateway_role, "clay_gateway_" <> String.trim_leading(url.path, "/")

  {env, role} when env == :prod or role == :gateway ->
    {repo, variable, pool_variable, ca_variable} =
      if role == :gateway do
        {Clay.Gateway.Repo, "GATEWAY_DATABASE_URL", "GATEWAY_POOL_SIZE",
         "GATEWAY_DATABASE_CA_CERT_FILE"}
      else
        {Clay.Repo, "DATABASE_URL", "POOL_SIZE", "DATABASE_CA_CERT_FILE"}
      end

    url = System.fetch_env!(variable) |> URI.parse()

    if role == :gateway and hd(String.split(url.userinfo || "", ":")) != "clay_gateway" do
      raise "GATEWAY_DATABASE_URL requires a dedicated gateway login"
    end

    query = URI.decode_query(url.query || "")

    if query["ssl"] == "false" do
      raise "#{variable} cannot disable TLS in production"
    end

    query = query |> Map.delete("ssl") |> URI.encode_query()
    url = %{url | query: if(query == "", do: nil, else: query)}

    trust =
      case System.get_env(ca_variable) do
        nil -> [cacerts: :public_key.cacerts_get()]
        path -> [cacertfile: path]
      end

    ssl =
      [
        verify: :verify_peer,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ] ++ trust

    config :clay, repo,
      url: URI.to_string(url),
      ssl: ssl,
      pool_size:
        String.to_integer(
          System.get_env(pool_variable, if(role == :gateway, do: "2", else: "10"))
        )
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

if role == :control do
  if config_env() == :prod or System.get_env("PHX_SERVER") not in [nil, "false"] do
    config :clay, ClayWeb.Endpoint, server: true
  end

  {:ok, bind_ip} =
    :inet.parse_address(String.to_charlist(System.get_env("CLAY_BIND_IP", "127.0.0.1")))

  config :clay, ClayWeb.Endpoint,
    http: [ip: bind_ip, port: String.to_integer(System.get_env("PORT", "4747"))]
end

if role == :gateway do
  {:ok, bind_ip} =
    :inet.parse_address(String.to_charlist(System.get_env("GATEWAY_BIND_IP", "0.0.0.0")))

  host = System.get_env("GATEWAY_HOST", "gateway.clay.internal")

  config :clay, ClayGateway.Endpoint,
    server: true,
    http: false,
    https: [
      ip: bind_ip,
      port: 444,
      websocket_options: [
        max_frame_size: 131_072,
        max_fragmented_message_size: 131_072,
        compress: false
      ],
      cipher_suite: :strong,
      # An idle TLS connection keeps its last records until it collects; see
      # Clay.Outbound.hibernate_after/0, which this must match.
      thousand_island_options: [
        transport_options: [hibernate_after: to_timeout(millisecond: 500)]
      ],
      keyfile: System.fetch_env!("GATEWAY_TLS_KEY_FILE"),
      certfile: System.fetch_env!("GATEWAY_TLS_CERT_FILE")
    ],
    url: [host: host, port: 444, scheme: "https"],
    check_origin: ["https://#{host}:444"],
    secret_key_base: System.fetch_env!("GATEWAY_SECRET_KEY_BASE")
end

if role == :control do
  config :clay, :screening_operator_token, System.get_env("CLAY_SCREENING_OPERATOR_TOKEN")
end

if role == :gateway do
  org_tpm_limit = System.fetch_env!("GATEWAY_ORG_TPM_LIMIT") |> String.to_integer()
  tpm_budget = System.fetch_env!("GATEWAY_TPM_BUDGET") |> String.to_integer()

  if tpm_budget < 304_000 or tpm_budget >= org_tpm_limit do
    raise "GATEWAY_TPM_BUDGET must be at least 304000 and below GATEWAY_ORG_TPM_LIMIT"
  end

  config :clay, :gateway_tpm_budget, tpm_budget
  config :clay, :gateway_tpm_startup_delay, to_timeout(minute: 1)
  config :clay, :gateway_deploy_token, System.get_env("CLAY_GATEWAY_DEPLOY_TOKEN")
  config :clay, :gateway_safety_key, System.get_env("GATEWAY_SAFETY_IDENTIFIER_KEY")

  # A body over 1 MiB gets 503 when BEAM memory plus about six times the size of it
  # and every other body over 1 MiB being read or held would pass this many MiB.
  # The default is the release's measured idle plus the body budget's worst
  # measured rise.
  memory_ceiling = System.get_env("GATEWAY_MEMORY_CEILING_MIB", "216") |> String.to_integer()

  if memory_ceiling < 1 do
    raise "GATEWAY_MEMORY_CEILING_MIB must be a positive number of MiB"
  end

  config :clay, :gateway_memory_ceiling, memory_ceiling * 1_048_576
end

case role do
  :gateway ->
    route =
      case System.get_env("GATEWAY_PROVIDER_ROUTE", "openai") do
        "openai" -> :openai
        "fallback" -> :fallback
        _ -> raise "GATEWAY_PROVIDER_ROUTE must be openai or fallback"
      end

    fallback_provider =
      case System.get_env("GATEWAY_FALLBACK_PROVIDER") do
        nil -> nil
        "azure" -> :azure
        "openrouter" -> :openrouter
        _ -> raise "GATEWAY_FALLBACK_PROVIDER must be azure or openrouter"
      end

    config :clay, :gateway_provider_route, route

    config :clay, :gateway_fallback,
      provider: fallback_provider,
      url: System.get_env("GATEWAY_FALLBACK_RESPONSES_URL"),
      model: System.get_env("GATEWAY_FALLBACK_MODEL"),
      approved: System.get_env("GATEWAY_FALLBACK_APPROVED") == "true"

    config :clay, :gateway_model_keys,
      openai: System.get_env("GATEWAY_OPENAI_API_KEY"),
      fallback: System.get_env("GATEWAY_FALLBACK_API_KEY")

    config :clay, :screening,
      jev: [api_key: System.get_env("GATEWAY_OPENROUTER_API_KEY")],
      moderation: [api_key: System.get_env("GATEWAY_OPENAI_API_KEY")]

    if private_key = System.get_env("GATEWAY_CREDENTIAL_PRIVATE_KEY") do
      case Base.decode64(private_key) do
        {:ok, <<_::binary-32>> = key} -> config :clay, :gateway_credential_private_key, key
        _ -> raise "GATEWAY_CREDENTIAL_PRIVATE_KEY must be a base64 X25519 private key"
      end
    end

    config :clay, :gateway_byo_openrouter,
      url: System.get_env("GATEWAY_BYO_OPENROUTER_URL", "https://openrouter.ai/api/v1/responses"),
      model: System.get_env("GATEWAY_BYO_OPENROUTER_MODEL")

  :control ->
    config :clay, :screening,
      jev: [api_key: System.get_env("OPENROUTER_API_KEY")],
      moderation: [api_key: System.get_env("OPENAI_MODERATION_API_KEY")]

    if key_id = System.get_env("CLAY_BYO_KMS_KEY_ID") do
      credentials =
        if aws_control?,
          do: :instance_role,
          else: [
            access_key_id: System.fetch_env!("AWS_ACCESS_KEY_ID"),
            secret_access_key: System.fetch_env!("AWS_SECRET_ACCESS_KEY"),
            token: System.get_env("AWS_SESSION_TOKEN")
          ]

      config :clay, :byo_kms,
        adapter: Clay.Byo.Kms.Aws,
        key_id: key_id,
        region: System.fetch_env!("AWS_REGION"),
        credentials: credentials
    end

    if public_key = System.get_env("CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY") do
      case Base.decode64(public_key) do
        {:ok, <<_::binary-32>> = key} -> config :clay, :byo_gateway_public_key, key
        _ -> raise "CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY must be a base64 X25519 public key"
      end
    end

    pkce =
      [
        auth_url: System.get_env("OPENROUTER_PKCE_AUTH_URL"),
        keys_url: System.get_env("OPENROUTER_PKCE_KEYS_URL")
      ]
      |> Enum.reject(fn {_, value} -> is_nil(value) end)

    if pkce != [], do: config(:clay, :openrouter_pkce, pkce)

  :worker ->
    :ok
end

if value = System.get_env("CLAY_SCREEN_CHAT") do
  case value do
    "true" ->
      config :clay, :screen_chat, true

    "false" ->
      if config_env() == :prod, do: raise("Production chat screening cannot be disabled")
      config :clay, :screen_chat, false

    _ ->
      raise "CLAY_SCREEN_CHAT must be true or false"
  end
end

if config_env() == :prod and not local?, do: config(:clay, :screen_chat, true)

# Jev offers a template before the first agent turn. Off until measured.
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

if role != :gateway and System.get_env("CLAY_MCP_TOKEN") do
  token = System.fetch_env!("CLAY_MCP_TOKEN")
  config :clay, :mcp_token, token
end

for {env, key} <- [{"CLAY_MCP_HOSTS", :mcp_hosts}, {"CLAY_MCP_ORIGINS", :mcp_origins}] do
  if value = System.get_env(env) do
    config :clay, key, String.split(value, ",", trim: true) |> Enum.map(&String.trim/1)
  end
end

if config_env() == :prod and role == :control and not local? do
  config :clay, :mail_from, System.fetch_env!("CLAY_MAIL_FROM")

  config :clay, Clay.Mailer,
    adapter: Clay.Mailer.SES,
    region: System.get_env("AWS_REGION", "us-east-1")

  secret_key_base = System.fetch_env!("SECRET_KEY_BASE")
  host = System.get_env("PHX_HOST", "example.com")

  config :clay, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :clay, ClayWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    check_origin: ["https://#{host}"],
    secret_key_base: secret_key_base
end

if role == :control do
  config :clay, Clay.Turnstile,
    site_key: System.get_env("TURNSTILE_SITE_KEY"),
    secret_key: System.get_env("TURNSTILE_SECRET_KEY"),
    hostname: System.get_env("TURNSTILE_HOSTNAME"),
    allow_test_keys: config_env() in [:dev, :test]
end

if config_env() == :prod and role == :control do
  site_key = System.get_env("TURNSTILE_SITE_KEY")
  secret_key = System.get_env("TURNSTILE_SECRET_KEY")
  hostname = System.get_env("TURNSTILE_HOSTNAME")

  if Enum.any?([site_key, secret_key, hostname], &(!is_nil(&1))) do
    complete? =
      Enum.all?([site_key, secret_key, hostname], &(is_binary(&1) and String.trim(&1) != ""))

    if not complete? or String.starts_with?(site_key, ["1x", "2x", "3x"]) or
         String.starts_with?(secret_key, ["1x", "2x", "3x"]) do
      raise "Production reservations require real Turnstile keys and a hostname"
    end

    config :clay, :reservation_sender, {"Clay", System.fetch_env!("CLAY_MAIL_FROM")}
  end
end

# Hosted, the control node is reachable only through cloudflared on loopback.
config :clay,
       :trusted_proxy_ips,
       System.get_env(
         "CLAY_TRUSTED_PROXY_IPS",
         if(role == :control and hosted, do: "127.0.0.1,::1", else: "")
       )
       |> String.split(",", trim: true)
       |> Enum.map(fn value ->
         case :inet.parse_address(String.to_charlist(String.trim(value))) do
           {:ok, ip} -> ip
           _ -> raise "CLAY_TRUSTED_PROXY_IPS must contain IP addresses"
         end
       end)

config :clay, :stripe,
  base_url: System.get_env("CLAY_STRIPE_BASE_URL", "http://127.0.0.1:12111/v1"),
  api_version: "2025-06-30.basil",
  secret_key: System.get_env("CLAY_STRIPE_TEST_KEY"),
  webhook_secret: System.get_env("CLAY_STRIPE_WEBHOOK_SECRET"),
  return_url: System.get_env("CLAY_BILLING_RETURN_URL", "http://localhost:4747/billing/return")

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
    screen_chat: false,
    agent_backends: ["codex"],
    mail_from: "clay@localhost"

  # Unhosted Clay reads plugins_dir, whose compile-time default is the build tree's.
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
