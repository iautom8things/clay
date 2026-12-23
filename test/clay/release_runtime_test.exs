defmodule Clay.ReleaseRuntimeTest do
  # shared: runtime configuration reads the process environment
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    previous = System.get_env("PHX_SERVER")
    System.delete_env("PHX_SERVER")

    on_exit(fn ->
      if previous,
        do: System.put_env("PHX_SERVER", previous),
        else: System.delete_env("PHX_SERVER")
    end)
  end

  test "development leaves server enablement to mix phx.server" do
    refute Keyword.has_key?(runtime(:dev)[ClayWeb.Endpoint], :server)

    System.put_env("PHX_SERVER", "true")
    assert runtime(:dev)[ClayWeb.Endpoint][:server]
  end

  test "database errors carry no row details or parameters" do
    for env <- [:dev, :test] do
      parameters = runtime(env)[Clay.Repo][:parameters]
      assert parameters[:log_error_verbosity] == "terse"
      assert parameters[:log_parameter_max_length] == "0"
      assert parameters[:log_parameter_max_length_on_error] == "0"
    end
  end

  test "production disables reloaders and redirects HTTP except health checks" do
    endpoint = Config.Reader.read!("config/prod.exs", env: :prod)[:clay][ClayWeb.Endpoint]
    refute endpoint[:code_reloader]
    assert endpoint[:watchers] == []

    ssl = Plug.SSL.init(endpoint[:force_ssl])
    assert Plug.SSL.call(Plug.Test.conn(:get, "/health"), ssl).status == nil
    conn = Plug.SSL.call(Plug.Test.conn(:get, "/projects"), ssl)
    assert conn.status == 301
    assert Plug.Conn.get_resp_header(conn, "location") == ["https://www.example.com/projects"]
  end

  test "a release locates the plugins' SDK outside the source checkout" do
    Clay.Test.Env.put_env(:bundled_plugins_dir, "/opt/clay/plugins")
    assert Clay.Plugins.Runner.sdk_dir() == "/opt/clay/plugins/sdk"
    assert {"PYTHONPATH", "/opt/clay/plugins/sdk"} in Clay.Plugins.Runner.env()
  end

  defp runtime(env), do: Config.Reader.read!(@runtime, env: env, target: :host)[:clay]
end
