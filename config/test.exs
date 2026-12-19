import Config

config :swoosh, :api_client, false

# Each MIX_TEST_PARTITION gets its own directories, as it gets its own database.
partition = System.get_env("MIX_TEST_PARTITION", "")

# Local parallel runs share one Postgres (max_connections=100) across up to 8
# partitions plus Clay Local, so bound each partition's pool size locally.
pool_size =
  cond do
    val = System.get_env("CLAY_TEST_POOL_SIZE") -> String.to_integer(val)
    partition == "" or System.get_env("CI") == "true" -> 10
    true -> 4
  end

config :clay, Clay.Repo,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: pool_size,
  # LiveViews and agents share one connection. CPU load can delay its next checkout.
  queue_target: to_timeout(second: 5)

config :clay, Oban, testing: :manual
config :clay, :workspace, Path.expand("../_build/test/workspace#{partition}", __DIR__)
config :clay, :export_dir, Path.expand("../_build/test/exports#{partition}", __DIR__)
# Stand-in mat PDFs that test_helper.exs writes, for Clay.Tracing.mat_path/1.
config :clay, :mat_dir, Path.expand("../_build/test/mat#{partition}", __DIR__)
config :clay, :poll_operational_metrics, false
config :clay, :history_thumbnails, false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :clay, ClayWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "FNTRbuxI1APImlfsFpwWnsU/o0IvRveQlbYeziO6yBvOvdT7GBya4jQqUupnG30s",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Fixture plugins (test/support/plugins) and settings of the test run's own.
config :clay,
  mcp_token: "clay-test-mcp-token",
  plugins_dir: Path.expand("../test/support/plugins", __DIR__),
  settings_file: Path.join(System.tmp_dir!(), "clay-test-settings-#{System.pid()}.json")

config :clay, Clay.Mailer, adapter: Swoosh.Adapters.Test

config :clay, sketch_spike: true

# BYO keys: a local KMS stand-in, a fixed gateway sealing keypair and a stubbed
# OpenRouter. Tests never reach openrouter.ai or AWS.
byo_gateway_private_key = Base.decode64!("YGdPLMeAEe2n4ZK/1QbVnVSyp9t7LR3uVLlI2GCt52Y=")

config :clay,
  byo_kms: [adapter: Clay.Byo.Kms.Local, master_key: :binary.copy(<<7>>, 32)],
  gateway_credential_private_key: byo_gateway_private_key,
  byo_gateway_public_key: elem(:crypto.generate_key(:ecdh, :x25519, byo_gateway_private_key), 0),
  openrouter_pkce: [request_options: [plug: {Req.Test, Clay.Byo.OpenRouter}]]

# Sign in with ChatGPT talks to a stubbed issuer; the token file is per test.
config :clay, :chatgpt, request_options: [plug: {Req.Test, Clay.ChatGPT.OAuth}]

# Tests that want narration or names turn them on with a stand-in CLI
# (Clay.Agent.Narrator, Clay.Agent.Namer).
config :clay, :narrator, enabled: false
config :clay, :namer, enabled: false

config :clay, :proposal_recovery, false
config :clay, :codex_app_server_binary, false
config :clay, :grok, false
config :clay, :proposal_startup_wait_ms, 0
