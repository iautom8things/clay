[
  import_deps: [:ecto, :ecto_sql, :phoenix],
  plugins: [Phoenix.LiveView.HTMLFormatter],
  inputs: [
    "*.{heex,ex,exs}",
    "{config,lib,test}/**/*.{heex,ex,exs}",
    "priv/repo/**/*.exs",
    "infra/cloudflare-tunnel/acceptance/*.exs",
    "infra/release/acceptance/*.exs",
    "infra/runner/acceptance/*.exs",
    "infra/codex/*.exs",
    "infra/gateway/*.exs"
  ]
]
