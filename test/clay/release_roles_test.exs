defmodule Clay.ReleaseRolesTest do
  # shared: application config bundled_plugins_dir, gateway_role, hosted is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @vars ~w(CLAY_ROLE DATABASE_URL GATEWAY_DATABASE_URL SECRET_KEY_BASE GATEWAY_SECRET_KEY_BASE CLAY_MAIL_FROM GATEWAY_TLS_KEY_FILE GATEWAY_TLS_CERT_FILE GATEWAY_HOST GATEWAY_POOL_SIZE GATEWAY_DATABASE_CA_CERT_FILE PHX_HOST PHX_SERVER CLAY_BIND_IP PORT CLAY_UPLOAD_BUCKET CLAY_PROJECT_BUCKET CLAY_PROJECT_KMS_KEY_ID CLAY_STORAGE_ENDPOINT AWS_REGION CLAY_GATEWAY_DEPLOY_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN CLAY_SCREENING_OPERATOR_TOKEN CLAY_MCP_TOKEN TURNSTILE_SITE_KEY TURNSTILE_SECRET_KEY OPENAI_API_KEY OPENAI_MODERATION_API_KEY OPENROUTER_API_KEY GATEWAY_OPENAI_API_KEY GATEWAY_FALLBACK_API_KEY GATEWAY_OPENROUTER_API_KEY GATEWAY_PROVIDER_ROUTE GATEWAY_FALLBACK_PROVIDER GATEWAY_FALLBACK_RESPONSES_URL GATEWAY_FALLBACK_MODEL GATEWAY_FALLBACK_APPROVED GATEWAY_ORG_TPM_LIMIT GATEWAY_TPM_BUDGET GATEWAY_MEMORY_CEILING_MIB GATEWAY_CREDENTIAL_PRIVATE_KEY GATEWAY_BYO_OPENROUTER_URL GATEWAY_BYO_OPENROUTER_MODEL CLAY_BYO_KMS_KEY_ID CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY OPENROUTER_PKCE_AUTH_URL OPENROUTER_PKCE_KEYS_URL CLAY_SANDBOX_CONFIG_FILE)

  setup do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})
    for key <- @vars, do: System.delete_env(key)

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)
  end

  test "worker production runtime needs no database, web, TLS or mail secrets" do
    System.put_env("CLAY_ROLE", "worker")
    clay = runtime()

    assert clay[:role] == :worker
    assert clay[:hosted]
    assert clay[:ecto_repos] == []
    refute Keyword.has_key?(clay, Clay.Repo)
    refute Keyword.has_key?(clay, Clay.Gateway.Repo)
    refute Keyword.has_key?(clay, ClayWeb.Endpoint)
    refute Keyword.has_key?(clay, ClayGateway.Endpoint)
    refute Keyword.has_key?(clay, Clay.Mailer)
  end

  test "gateway uses dedicated credentials and serves TLS only on 444" do
    gateway_env()
    System.put_env("DATABASE_URL", "invalid control credentials")
    System.put_env("GATEWAY_DATABASE_CA_CERT_FILE", "/certs/ca.pem")
    System.put_env("CLAY_GATEWAY_DEPLOY_TOKEN", "gateway-deploy-canary")
    clay = runtime()

    assert clay[:gateway_deploy_token] == "gateway-deploy-canary"
    assert clay[:role] == :gateway
    assert clay[:ecto_repos] == []
    refute Keyword.has_key?(clay, Clay.Repo)
    refute Keyword.has_key?(clay, ClayWeb.Endpoint)
    refute Keyword.has_key?(clay, Clay.Mailer)
    assert clay[Clay.Gateway.Repo][:url] == System.fetch_env!("GATEWAY_DATABASE_URL")
    assert clay[Clay.Gateway.Repo][:pool_size] == 2
    assert clay[Clay.Gateway.Repo][:ssl][:verify] == :verify_peer
    assert clay[Clay.Gateway.Repo][:ssl][:cacertfile] == "/certs/ca.pem"

    endpoint = clay[ClayGateway.Endpoint]
    assert endpoint[:server]
    assert endpoint[:http] == false
    assert endpoint[:https][:port] == 444
    assert endpoint[:https][:keyfile] == "/certs/gateway.key"
    assert endpoint[:https][:certfile] == "/certs/gateway.pem"

    assert endpoint[:https][:websocket_options] == [
             max_frame_size: 131_072,
             max_fragmented_message_size: 131_072,
             compress: false
           ]

    assert endpoint[:check_origin] == ["https://gateway.test:444"]
  end

  test "gateway never falls back to the control database" do
    gateway_env()
    System.delete_env("GATEWAY_DATABASE_URL")
    System.put_env("DATABASE_URL", "ecto://control@localhost/control")

    assert_raise System.EnvError, ~r/GATEWAY_DATABASE_URL/, fn -> runtime() end
  end

  test "gateway defaults to primary and leaves the M14 fallback choice unconfigured" do
    gateway_env()
    clay = runtime()
    assert clay[:gateway_provider_route] == :openai
    assert clay[:gateway_fallback] == [provider: nil, url: nil, model: nil, approved: false]
  end

  test "gateway runtime selects either fallback provider from config" do
    gateway_env()

    for provider <- ~w(azure openrouter) do
      System.put_env(%{
        "GATEWAY_PROVIDER_ROUTE" => "fallback",
        "GATEWAY_FALLBACK_PROVIDER" => provider,
        "GATEWAY_FALLBACK_RESPONSES_URL" => "https://provider.test/v1/responses",
        "GATEWAY_FALLBACK_MODEL" => "approved-sol-alias",
        "GATEWAY_FALLBACK_APPROVED" => "true"
      })

      clay = runtime()
      assert clay[:gateway_provider_route] == :fallback

      assert clay[:gateway_fallback][:provider] ==
               if(provider == "azure", do: :azure, else: :openrouter)

      assert clay[:gateway_fallback][:url] == "https://provider.test/v1/responses"
      assert clay[:gateway_fallback][:model] == "approved-sol-alias"
      assert clay[:gateway_fallback][:approved]
    end

    System.put_env("CLAY_ROLE", "worker")
    refute Keyword.has_key?(runtime(), :gateway_fallback)
    refute Keyword.has_key?(runtime(), :gateway_model_keys)
  end

  test "unknown route and fallback provider fail runtime configuration" do
    gateway_env()
    System.put_env("GATEWAY_PROVIDER_ROUTE", "automatic")

    assert_raise RuntimeError, "GATEWAY_PROVIDER_ROUTE must be openai or fallback", fn ->
      runtime()
    end

    System.put_env("GATEWAY_PROVIDER_ROUTE", "openai")
    System.put_env("GATEWAY_FALLBACK_PROVIDER", "unknown")

    assert_raise RuntimeError, "GATEWAY_FALLBACK_PROVIDER must be azure or openrouter", fn ->
      runtime()
    end
  end

  test "gateway requires a budget below the org tier that fits every permitted request" do
    gateway_env()
    assert runtime()[:gateway_tpm_budget] == 500_000

    for budget <- ["303999", "1000000", "1000001"] do
      System.put_env("GATEWAY_TPM_BUDGET", budget)

      assert_raise RuntimeError,
                   "GATEWAY_TPM_BUDGET must be at least 304000 and below GATEWAY_ORG_TPM_LIMIT",
                   fn -> runtime() end
    end

    System.put_env("GATEWAY_TPM_BUDGET", "304000")
    assert runtime()[:gateway_tpm_budget] == 304_000
    System.delete_env("GATEWAY_ORG_TPM_LIMIT")
    assert_raise System.EnvError, ~r/GATEWAY_ORG_TPM_LIMIT/, fn -> runtime() end
    System.put_env("GATEWAY_ORG_TPM_LIMIT", "1000000")
    System.delete_env("GATEWAY_TPM_BUDGET")
    assert_raise System.EnvError, ~r/GATEWAY_TPM_BUDGET/, fn -> runtime() end
  end

  test "gateway refuses large bodies past a 216 MiB memory ceiling unless configured" do
    gateway_env()
    assert runtime()[:gateway_memory_ceiling] == 216 * 1_048_576

    System.put_env("GATEWAY_MEMORY_CEILING_MIB", "240")
    assert runtime()[:gateway_memory_ceiling] == 240 * 1_048_576

    System.put_env("GATEWAY_MEMORY_CEILING_MIB", "0")

    assert_raise RuntimeError,
                 "GATEWAY_MEMORY_CEILING_MIB must be a positive number of MiB",
                 fn ->
                   runtime()
                 end
  end

  test "gateway config uses its model keys and ignores inherited control secrets" do
    gateway_env()

    for key <-
          ~w(CLAY_UPLOAD_BUCKET CLAY_PROJECT_BUCKET AWS_REGION CLAY_GATEWAY_DEPLOY_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN CLAY_SCREENING_OPERATOR_TOKEN CLAY_MCP_TOKEN TURNSTILE_SECRET_KEY OPENAI_API_KEY OPENAI_MODERATION_API_KEY OPENROUTER_API_KEY),
        do: System.put_env(key, "control-canary")

    System.put_env(%{
      "GATEWAY_OPENAI_API_KEY" => "gateway-model-canary",
      "GATEWAY_FALLBACK_API_KEY" => "gateway-fallback-canary",
      "GATEWAY_OPENROUTER_API_KEY" => "gateway-screening-canary"
    })

    clay = runtime()

    assert clay[:gateway_model_keys] == [
             openai: "gateway-model-canary",
             fallback: "gateway-fallback-canary"
           ]

    assert clay[:screening] == [
             jev: [api_key: "gateway-screening-canary"],
             moderation: [api_key: "gateway-model-canary"]
           ]

    for key <- [
          :upload_s3,
          :project_storage,
          Clay.AWS.InstanceRole,
          :screening_operator_token,
          :mcp_token,
          Clay.Turnstile,
          Clay.Mailer,
          Clay.Repo
        ],
        do: refute(Keyword.has_key?(clay, key))
  end

  test "BYO keys: control gets KMS and the gateway's public key, only the gateway gets the private key" do
    {public, private} = Clay.Byo.Seal.generate_keypair()

    System.put_env(%{
      "DATABASE_URL" => "ecto://control@localhost/control",
      "SECRET_KEY_BASE" => String.duplicate("test", 16),
      "CLAY_MAIL_FROM" => "test@clay.example",
      "PHX_HOST" => "clay.example",
      "AWS_REGION" => "us-east-1",
      "AWS_ACCESS_KEY_ID" => "AKIDFIXTURE",
      "AWS_SECRET_ACCESS_KEY" => "fixture",
      "CLAY_BYO_KMS_KEY_ID" => "alias/clay-byo",
      "CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY" => public,
      "GATEWAY_CREDENTIAL_PRIVATE_KEY" => private
    })

    control = runtime()
    assert control[:byo_kms][:adapter] == Clay.Byo.Kms.Aws
    assert control[:byo_kms][:key_id] == "alias/clay-byo"
    assert control[:byo_gateway_public_key] == Base.decode64!(public)
    refute Keyword.has_key?(control, :gateway_credential_private_key)

    System.put_env("CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY", "short")

    assert_raise RuntimeError, ~r/CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY/, fn -> runtime() end

    for key <-
          ~w(DATABASE_URL SECRET_KEY_BASE CLAY_MAIL_FROM PHX_HOST CLAY_GATEWAY_CREDENTIAL_PUBLIC_KEY),
        do: System.delete_env(key)

    gateway_env()
    System.put_env("GATEWAY_BYO_OPENROUTER_MODEL", "openai/sol")
    gateway = runtime()
    assert gateway[:gateway_credential_private_key] == Base.decode64!(private)
    assert gateway[:gateway_byo_openrouter][:model] == "openai/sol"
    assert gateway[:gateway_byo_openrouter][:url] == "https://openrouter.ai/api/v1/responses"
    refute Keyword.has_key?(gateway, :byo_kms)

    System.put_env("GATEWAY_CREDENTIAL_PRIVATE_KEY", "short")
    assert_raise RuntimeError, ~r/GATEWAY_CREDENTIAL_PRIVATE_KEY/, fn -> runtime() end
  end

  test "gateway refuses an owner login and unencrypted database connections" do
    gateway_env()
    System.put_env("GATEWAY_DATABASE_URL", "ecto://postgres@localhost/gateway")

    assert_raise RuntimeError, "GATEWAY_DATABASE_URL requires a dedicated gateway login", fn ->
      runtime()
    end

    System.put_env("GATEWAY_DATABASE_URL", "ecto://clay_gateway@localhost/gateway?ssl=false")

    assert_raise RuntimeError, "GATEWAY_DATABASE_URL cannot disable TLS in production", fn ->
      runtime()
    end
  end

  test "test runs give each database its own gateway login, named as a plain identifier" do
    role = Application.fetch_env!(:clay, :gateway_role)
    assert role == "clay_gateway_" <> Clay.Repo.config()[:database]

    Application.put_env(:clay, :gateway_role, "clay_gateway; DROP ROLE postgres")
    on_exit(fn -> Application.put_env(:clay, :gateway_role, role) end)

    assert_raise RuntimeError,
                 ~r/not a plain Postgres identifier/,
                 &Clay.Release.install_gateway_role/0
  end

  test "gateway requires its certificate and private key at startup" do
    gateway_env()
    System.delete_env("GATEWAY_TLS_KEY_FILE")
    assert_raise System.EnvError, ~r/GATEWAY_TLS_KEY_FILE/, fn -> runtime() end
    System.put_env("GATEWAY_TLS_KEY_FILE", "/certs/gateway.key")
    System.delete_env("GATEWAY_TLS_CERT_FILE")
    assert_raise System.EnvError, ~r/GATEWAY_TLS_CERT_FILE/, fn -> runtime() end
  end

  test "control defaults to loopback and explicitly pins the public origin" do
    System.put_env(%{
      "DATABASE_URL" => "ecto://control@localhost/control",
      "SECRET_KEY_BASE" => String.duplicate("test", 16),
      "CLAY_MAIL_FROM" => "test@clay.example",
      "PHX_HOST" => "clay.example"
    })

    clay = runtime()
    endpoint = clay[ClayWeb.Endpoint]
    assert clay[:role] == :control
    assert clay[:ecto_repos] == [Clay.Repo]
    assert endpoint[:server]
    assert endpoint[:http][:ip] == {127, 0, 0, 1}
    assert endpoint[:check_origin] == ["https://clay.example"]
    assert endpoint[:url] == [host: "clay.example", port: 443, scheme: "https"]
  end

  test "on AWS, control signs both buckets with its instance role, whatever keys its environment holds" do
    System.put_env(%{
      "DATABASE_URL" => "ecto://control@localhost/control",
      "SECRET_KEY_BASE" => String.duplicate("test", 16),
      "CLAY_MAIL_FROM" => "test@clay.example",
      "PHX_HOST" => "clay.example",
      "AWS_REGION" => "us-east-1",
      "CLAY_UPLOAD_BUCKET" => "clay-uploads",
      "CLAY_PROJECT_BUCKET" => "clay-projects",
      "CLAY_PROJECT_KMS_KEY_ID" => "arn:aws:kms:us-east-1:222222222222:key/fixture"
    })

    role = %{credentials: :instance_role}

    for keys <- [%{}, %{"AWS_ACCESS_KEY_ID" => "AKIDSES", "AWS_SECRET_ACCESS_KEY" => "ses"}] do
      System.put_env(keys)
      clay = runtime()
      assert clay[:upload_s3] == Map.merge(%{bucket: "clay-uploads", region: "us-east-1"}, role)

      assert clay[:project_storage] ==
               {Clay.Storage.S3,
                Map.merge(
                  %{
                    bucket: "clay-projects",
                    region: "us-east-1",
                    kms_key_id: "arn:aws:kms:us-east-1:222222222222:key/fixture",
                    endpoint: nil
                  },
                  role
                )}

      assert clay[Clay.AWS.InstanceRole] == []
    end

    static = %{access_key_id: "AKIDSES", secret_access_key: "ses", session_token: nil}

    # MinIO, and development, sign storage with the environment's keys (SES
    # still signs with the role, so production keeps it running).
    System.put_env("CLAY_STORAGE_ENDPOINT", "http://127.0.0.1:9000")
    clay = runtime()
    assert {Clay.Storage.S3, project} = clay[:project_storage]
    assert Map.take(project, Map.keys(static) ++ [:credentials]) == static
    assert Map.take(clay[:upload_s3], Map.keys(static) ++ [:credentials]) == static

    System.delete_env("CLAY_STORAGE_ENDPOINT")
    clay = Config.Reader.read!(@runtime, env: :dev, target: :host)[:clay]
    assert {Clay.Storage.S3, project} = clay[:project_storage]
    assert Map.take(project, Map.keys(static) ++ [:credentials]) == static
    refute Keyword.has_key?(clay, Clay.AWS.InstanceRole)
  end

  test "on AWS, control signs ECS, BYO KMS and SES with roles and reads no AWS keys from its environment" do
    sandbox = Path.join(System.tmp_dir!(), "clay-sandbox-#{Ecto.UUID.generate()}.json")
    on_exit(fn -> File.rm(sandbox) end)
    launch_role = "arn:aws:iam::333333333333:role/clay-production-launch"
    digest = "sha256:" <> String.duplicate("a", 64)

    profile = %{
      "image" => "clay-design@" <> digest,
      "image_digest" => digest,
      "task_definition" => "arn:aws:ecs:us-east-1:333333333333:task-definition/clay-design:1",
      "container" => "worker"
    }

    ecs = %{
      "adapter" => "ecs",
      "cluster" => "arn:aws:ecs:us-east-1:333333333333:cluster/clay-production",
      "subnets" => ["subnet-00000000000000003"],
      "security_groups" => ["sg-00000000000000002"],
      "profiles" => %{"design" => profile, "export" => profile}
    }

    File.write!(sandbox, Jason.encode!(Map.put(ecs, "role_arn", launch_role)))

    System.put_env(%{
      "DATABASE_URL" => "ecto://control@localhost/control",
      "SECRET_KEY_BASE" => String.duplicate("test", 16),
      "CLAY_MAIL_FROM" => "test@clay.example",
      "PHX_HOST" => "clay.example",
      "AWS_REGION" => "us-east-1",
      "CLAY_SANDBOX_CONFIG_FILE" => sandbox,
      "CLAY_BYO_KMS_KEY_ID" => "alias/clay-byo",
      "CLAY_UPLOAD_BUCKET" => "clay-uploads",
      "CLAY_PROJECT_BUCKET" => "clay-projects"
    })

    # It reads without AWS keys, and keys in the environment change nothing.
    clay = runtime()

    System.put_env(%{
      "AWS_ACCESS_KEY_ID" => "AKIDCANARY",
      "AWS_SECRET_ACCESS_KEY" => "secret-canary",
      "AWS_SESSION_TOKEN" => "token-canary"
    })

    assert runtime() == clay
    refute inspect(clay, limit: :infinity, printable_limit: :infinity) =~ "CANARY"
    refute inspect(clay, limit: :infinity, printable_limit: :infinity) =~ "canary"

    assert clay[:sandbox].signing == [
             service: :ecs,
             region: "us-east-1",
             credentials: {:assume_role, launch_role}
           ]

    assert clay[:byo_kms][:credentials] == :instance_role
    assert clay[Clay.Mailer] == [adapter: Clay.Mailer.SES, region: "us-east-1"]
    assert clay[Clay.AWS.InstanceRole] == []
    assert clay[Clay.AWS.AssumedRole] == [region: "us-east-1"]

    # ECS without its launch role, or with a malformed one, refuses to boot
    # rather than sign with keys.
    for config <- [ecs, Map.put(ecs, "role_arn", "arn:aws:iam::3333:role/launch")] do
      File.write!(sandbox, Jason.encode!(config))

      assert_raise RuntimeError,
                   "Invalid sandbox configuration or missing launch credentials",
                   fn -> runtime() end
    end

    # Off AWS, nothing polls IMDS for the keys that would assume the launch role.
    File.write!(sandbox, Jason.encode!(Map.put(ecs, "role_arn", launch_role)))
    clay = Config.Reader.read!(@runtime, env: :dev, target: :host)[:clay]
    assert clay[Clay.AWS.AssumedRole] == [region: "us-east-1"]
    refute Keyword.has_key?(clay, Clay.AWS.InstanceRole)

    # Development signs BYO KMS with the environment's keys.
    System.delete_env("CLAY_SANDBOX_CONFIG_FILE")
    clay = Config.Reader.read!(@runtime, env: :dev, target: :host)[:clay]

    assert clay[:byo_kms][:credentials] == [
             access_key_id: "AKIDCANARY",
             secret_access_key: "secret-canary",
             token: "token-canary"
           ]

    refute Keyword.has_key?(clay, Clay.AWS.AssumedRole)
  end

  test "an unknown role fails before startup" do
    System.put_env("CLAY_ROLE", "unknown")

    assert_raise RuntimeError, "CLAY_ROLE must be control, gateway, or worker", fn ->
      runtime()
    end
  end

  test "development leaves server enablement to mix phx.server" do
    clay = Config.Reader.read!(@runtime, env: :dev, target: :host)[:clay]
    refute Keyword.has_key?(clay[ClayWeb.Endpoint], :server)

    System.put_env("PHX_SERVER", "true")
    clay = Config.Reader.read!(@runtime, env: :dev, target: :host)[:clay]
    assert clay[ClayWeb.Endpoint][:server]
  end

  test "production disables reloaders and redirects HTTP except health checks" do
    clay = Config.Reader.read!("config/prod.exs", env: :prod)[:clay]

    for endpoint <- [ClayWeb.Endpoint, ClayGateway.Endpoint] do
      refute clay[endpoint][:code_reloader]
      assert clay[endpoint][:watchers] == []
    end

    ssl = Plug.SSL.init(clay[ClayWeb.Endpoint][:force_ssl])
    assert Plug.SSL.call(Plug.Test.conn(:get, "/health"), ssl).status == nil
    conn = Plug.SSL.call(Plug.Test.conn(:get, "/projects"), ssl)
    assert conn.status == 301
    assert Plug.Conn.get_resp_header(conn, "location") == ["https://www.example.com/projects"]
  end

  test "the control tree retains local functionality and worker omits web and database children" do
    control = child_ids(:control)
    worker = child_ids(:worker)
    refute Clay.AWS.InstanceRole in control
    refute Clay.AWS.AssumedRole in control

    assert ClayWeb.Endpoint in control
    assert ClayWeb.DownloadEndpoint in control
    assert Clay.Downloads.Preparation in control
    assert Clay.Repo in control
    assert Oban in control
    assert Clay.Local3D in control
    assert Clay.Plugins.Registry in worker
    assert Clay.AgentSup in worker
    assert Clay.Runner.Worker in worker
    refute ClayWeb.Endpoint in worker
    refute ClayWeb.DownloadEndpoint in worker
    refute Clay.Downloads.Preparation in worker
    refute ClayGateway.Endpoint in worker
    refute Clay.Repo in worker
    refute Clay.Gateway.Repo in worker
    refute Oban in worker
    refute DNSCluster in worker
    refute Clay.Local3D in worker
  end

  test "configured, the instance role and the roles it assumes start in control before anything that signs" do
    for {server, opts} <- [
          {Clay.AWS.InstanceRole, []},
          {Clay.AWS.AssumedRole, region: "us-east-1"}
        ] do
      previous = Application.fetch_env(:clay, server)
      Application.put_env(:clay, server, opts)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:clay, server, value)
          :error -> Application.delete_env(:clay, server)
        end
      end)
    end

    control = child_ids(:control)
    position = &Enum.find_index(control, fn id -> id == &1 end)
    assert position.(Clay.AWS.InstanceRole) < position.(Clay.AWS.AssumedRole)

    for later <- [Oban, ClayWeb.Endpoint],
        do: assert(position.(Clay.AWS.AssumedRole) < position.(later))

    for role <- [:worker, :gateway],
        server <- [Clay.AWS.InstanceRole, Clay.AWS.AssumedRole],
        do: refute(server in child_ids(role))
  end

  test "gateway starts its endpoint, restricted repo, drain tracker and command listener" do
    assert child_ids(:gateway) == [
             Clay.Observability.Reporter,
             ClayWeb.Telemetry,
             Clay.Gateway.Repo,
             Clay.Gateway.Limits,
             Clay.Gateway.BootstrapAdmission,
             Clay.Gateway.TPMBudget,
             Clay.Gateway.StreamSupervisor,
             Clay.Gateway.Streams,
             Clay.Gateway.Drain,
             Phoenix.PubSub.Supervisor,
             Clay.Runner.Notifications,
             ClayGateway.Endpoint
           ]
  end

  test "a release locates the bundled catalog and SDK outside the source checkout" do
    keys = [:hosted, :bundled_plugins_dir]
    previous = Map.new(keys, &{&1, Application.fetch_env(:clay, &1)})
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :bundled_plugins_dir, "/opt/clay/plugins")

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    assert Clay.Plugins.Registry.dir() == "/opt/clay/plugins"
    assert Clay.Plugins.Registry.bundled?(%{"dir" => "/opt/clay/plugins/repair"})
    refute Clay.Plugins.Registry.bundled?(%{"dir" => "/work/plugins/repair"})
    assert Clay.Plugins.Runner.sdk_dir() == "/opt/clay/plugins/sdk"
    assert {"PYTHONPATH", "/opt/clay/plugins/sdk"} in Clay.Plugins.Runner.env()

    # Clay Local is not hosted and still runs from the image.
    Application.put_env(:clay, :hosted, false)
    assert Clay.Plugins.Runner.sdk_dir() == "/opt/clay/plugins/sdk"
  end

  defp child_ids(role) do
    Enum.map(Clay.Application.children(role), &Supervisor.child_spec(&1, []).id)
  end

  defp runtime, do: Config.Reader.read!(@runtime, env: :prod, target: :host)[:clay]

  defp gateway_env do
    System.put_env(%{
      "CLAY_ROLE" => "gateway",
      "GATEWAY_DATABASE_URL" => "ecto://clay_gateway@localhost/gateway",
      "GATEWAY_SECRET_KEY_BASE" => String.duplicate("test", 16),
      "GATEWAY_TLS_KEY_FILE" => "/certs/gateway.key",
      "GATEWAY_TLS_CERT_FILE" => "/certs/gateway.pem",
      "GATEWAY_HOST" => "gateway.test",
      "GATEWAY_ORG_TPM_LIMIT" => "1000000",
      "GATEWAY_TPM_BUDGET" => "500000"
    })
  end
end
