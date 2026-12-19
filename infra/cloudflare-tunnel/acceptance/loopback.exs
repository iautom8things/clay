import Config

host = System.fetch_env!("PHX_HOST")
port = System.get_env("PORT", "4747") |> String.to_integer()

config :clay, ClayWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: port],
  server: true,
  url: [host: host, scheme: "https", port: 443],
  check_origin: ["https://#{host}"],
  code_reloader: false,
  debug_errors: false,
  watchers: false

config :clay,
  workspace: System.fetch_env!("CLAY_WORKSPACE"),
  dns_cluster_query: :ignore
