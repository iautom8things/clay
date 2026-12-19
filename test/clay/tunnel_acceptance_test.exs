defmodule Clay.TunnelAcceptanceTest do
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @acceptance_config Path.expand("../../infra/cloudflare-tunnel/acceptance/loopback.exs", __DIR__)

  test "acceptance config overrides production and development wildcard listeners before startup" do
    env = %{
      "PHX_HOST" => "app-test.example.com",
      "CLAY_MAIL_FROM" => "test@example.com",
      "PORT" => "8080",
      "CLAY_BIND_IP" => "0.0.0.0",
      "DATABASE_URL" => "ecto://local@localhost/clay_tunnel_acceptance_test",
      "CLAY_WORKSPACE" => Path.expand("tmp/tunnel-acceptance"),
      "SECRET_KEY_BASE" => Application.fetch_env!(:clay, ClayWeb.Endpoint)[:secret_key_base]
    }

    previous = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)
    System.put_env(env)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    for environment <- [:dev, :prod] do
      existing =
        "config/config.exs"
        |> Config.Reader.read!(env: environment)
        |> Config.Reader.merge(Config.Reader.read!("config/runtime.exs", env: environment))

      assert existing[:clay][ClayWeb.Endpoint][:http][:ip] in [
               {0, 0, 0, 0},
               {0, 0, 0, 0, 0, 0, 0, 0}
             ]

      config = Config.Reader.merge(existing, Config.Reader.read!(@acceptance_config))
      endpoint = config[:clay][ClayWeb.Endpoint]

      assert endpoint[:http][:ip] == {127, 0, 0, 1}
      assert endpoint[:http][:port] == 8080
      assert endpoint[:server]
      assert endpoint[:url][:host] == "app-test.example.com"
      assert endpoint[:url][:scheme] == "https"
      assert endpoint[:url][:port] == 443
      assert endpoint[:check_origin] == ["https://app-test.example.com"]
      refute endpoint[:code_reloader]
      refute endpoint[:watchers]
      assert endpoint[:secret_key_base] == existing[:clay][ClayWeb.Endpoint][:secret_key_base]
      assert endpoint[:adapter] == Bandit.PhoenixAdapter
      assert config[:clay][:workspace] == env["CLAY_WORKSPACE"]
    end
  end
end
