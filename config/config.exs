# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# mdex fetches its precompiled NIF at compile time. The Cloudflare mirror
# serves the same checksummed artifacts and survives GitHub release outages.
config :mdex_native, artifact_source: :cloudflare
import_config "billing.exs"

config :clay, :scopes,
  user: [
    default: true,
    module: Clay.Accounts.Scope,
    assign_key: :current_scope,
    access_path: [:user, :id],
    schema_key: :user_id,
    schema_type: :binary_id,
    schema_table: :users,
    test_data_fixture: Clay.AccountsFixtures,
    test_setup_helper: :register_and_log_in_user
  ]

mac? = match?({:unix, :darwin}, :os.type())

config :clay,
  ecto_repos: [Clay.Repo],
  mail_from: "hello@localhost",
  hosted: false,
  mcp_token: nil,
  generators: [timestamp_type: :utc_datetime],
  workspace: System.get_env("CLAY_WORKSPACE", Path.expand("~/Clay")),
  openscad: System.get_env("CLAY_OPENSCAD", "openscad"),
  claude: System.get_env("CLAY_CLAUDE", "claude"),
  # How Claude turns run (Clay.Agent.Claude): :sdk or :cli. config/dev.exs picks :sdk.
  claude_transport: :cli,
  codex_transport: :exec,
  codex: System.get_env("CLAY_CODEX", "codex"),
  grok: System.get_env("CLAY_GROK", "grok"),
  # Flat Codex TOML keys, passed as -c overrides on new and resumed turns.
  codex_config: %{},
  codex_providers: %{
    "openrouter" => %{
      "name" => "OpenRouter",
      "base_url" => "https://openrouter.ai/api/v1",
      "env_key" => "OPENROUTER_API_KEY",
      "wire_api" => "responses"
    }
  },
  usage_pricing: %{
    "codex" => %{
      "gpt-6.1-sol" => %{
        "basis" => "GPT-6.1 Sol standard short-context rates, 2026-11-05",
        "rates" => %{
          "ordinary_input" => 2.0,
          "cache_write" => 2.5,
          "cache_read" => 0.1,
          "output" => 10.0
        }
      },
      "gpt-6-astra" => %{
        "basis" => "GPT-6 Astra standard short-context rates, 2026-11-05",
        "rates" => %{
          "ordinary_input" => 10.0,
          "cache_write" => 12.5,
          "cache_read" => 1.0,
          "output" => 50.0
        }
      },
      "gpt-6.1-terra" => %{
        "basis" => "GPT-6.1 Terra standard short-context rates, 2026-11-05",
        "rates" => %{
          "ordinary_input" => 1.0,
          "cache_write" => 1.25,
          "cache_read" => 0.05,
          "output" => 5.0
        }
      },
      "gpt-6-luna" => %{
        "basis" => "GPT-6 Luna standard short-context rates, 2026-11-05",
        "rates" => %{
          "ordinary_input" => 0.1,
          "cache_write" => 0.125,
          "cache_read" => 0.01,
          "output" => 0.5
        }
      }
    }
  },
  # Runtime environment overrides are in config/runtime.exs.
  bambu_cli: if(mac?, do: "/Applications/BambuStudio.app/Contents/MacOS/BambuStudio"),
  bambu_profiles_root:
    if(mac?, do: "/Applications/BambuStudio.app/Contents/Resources/profiles/BBL"),
  bambu_version: nil,
  bambu_open: ["open", "--arch", "x86_64", "-b", "com.bambulab.bambu-studio"],
  designer: "Clay",
  py_project: Path.expand("../py", __DIR__),
  local3d_project: Path.expand("../local3d", __DIR__),
  capture_bin: Path.expand("../native/capture/bin/clay-capture", __DIR__),
  # Plugins (docs/PLUGINS.md): one folder each. Settings (printers, measured
  # fits) default to <workspace>/.clay-settings.json when this is nil.
  plugins_dir: Path.expand("../plugins", __DIR__),
  settings_file: nil

config :clay, Oban,
  repo: Clay.Repo,
  engine: Oban.Engines.Basic,
  plugins: [
    {Oban.Cron,
     crontab: [
       {"0 3 * * *", Clay.Storage.PruneWorker},
       {"15 * * * *", Clay.Billing.TrialWaitlist},
       {"*/10 * * * *", Clay.Retention.ExportJob, args: %{sweep: true}},
       {"30 4 * * *", Clay.Billing.TrialSignals}
     ]}
  ],
  # One mirror run at a time: control is one node (Clay.Storage.Mirror).
  # Fit photos (Clay.FitClaims.PhotoJob) never take a slot a launch needs.
  queues: [default: 10, pipeline: 4, proposal_checks: 2, exports: 1, mirror: 1, photos: 2]

config :swoosh, :api_client, Swoosh.ApiClient.Req
config :clay, Clay.Mailer, adapter: Swoosh.Adapters.Local
config :clay, :reservation_sender, {"Clay", "founders@clay.example"}

# Configure the endpoint
config :clay, ClayWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  # A kept-alive connection renders each page in its own process; collect the
  # garbage after every request, not every 5th (ClayWeb.PageLoads).
  http: [http_1_options: [gc_every_n_keepalive_requests: 1]],
  render_errors: [
    formats: [html: ClayWeb.ErrorHTML, json: ClayWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Clay.PubSub,
  live_view: [signing_salt: "BiX/PfuP"]

config :clay, ClayGateway.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: Clay.PubSub,
  render_errors: [formats: [json: ClayWeb.ErrorJSON], layout: false]

config :clay, ClayWeb.DownloadEndpoint,
  adapter: Bandit.PhoenixAdapter,
  server: false,
  pubsub_server: Clay.PubSub,
  render_errors: [formats: [html: ClayWeb.ErrorHTML], layout: false]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  path: Path.expand("../assets/bin/esbuild.mjs", __DIR__),
  clay: [
    args:
      ~w(js/app.js --bundle --format=esm --splitting --chunk-names=studio/[name]-[hash] --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --external:/assets/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # /dev/sketch, the OpenSCAD WebAssembly spike: dev only, kept out of app.js and assets.deploy.
  sketch: [
    args:
      ~w(js/sketch_page.js js/openscad_worker.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --external:/assets/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.12",
  clay: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :tenant_id, :project_id, :session_id, :job_id]

config :clay, :metrics_sinks, []

# 3D formats Clay accepts as uploads (LiveView's accept list needs a MIME type for each)
config :mime, :types, %{
  "model/vnd.usdz+zip" => ["usdz"],
  "model/vnd.usd" => ["usd"],
  "model/obj" => ["obj"],
  "model/x-ply" => ["ply"],
  "model/stl" => ["stl"],
  "model/gltf-binary" => ["glb"],
  "model/gltf+json" => ["gltf"],
  "model/3mf" => ["3mf"],
  "model/x-off" => ["off"],
  "model/step" => ["step", "stp"],
  "text/x-openscad" => ["scad"]
}

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

config :phoenix, :filter_parameters, [
  "password",
  "cf-turnstile-response",
  "token",
  "capability",
  "_live_referer",
  "text",
  "code",
  "code_verifier",
  "answer",
  "prompt",
  "photos",
  "photo",
  "image",
  "signed_url",
  "url",
  "stderr",
  "authorization",
  "api_key"
]

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
