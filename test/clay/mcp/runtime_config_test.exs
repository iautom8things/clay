defmodule Clay.MCP.RuntimeConfigTest do
  # Runtime configuration reads the process environment.
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :mcp

  setup do
    keys = [
      "CLAY_BIND_IP",
      "CLAY_MCP_TOKEN",
      "CLAY_MCP_HOSTS",
      "CLAY_MCP_ORIGINS",
      "DATABASE_URL",
      "SECRET_KEY_BASE",
      "CLAY_LOCAL",
      "CLAY_BUNDLED_PLUGINS_DIR"
    ]

    previous = Map.new(keys, &{&1, System.get_env(&1)})
    Enum.each(keys, &System.delete_env/1)
    System.put_env("DATABASE_URL", "ecto://local@localhost/clay_mcp_runtime_test")
    System.put_env("CLAY_LOCAL", "true")
    System.put_env("CLAY_BUNDLED_PLUGINS_DIR", "/opt/clay/plugins")
    System.put_env("SECRET_KEY_BASE", String.duplicate("runtime-config-test", 4))

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)
  end

  test "development and the release bind to loopback by default" do
    for env <- [:dev, :prod] do
      config = Config.Reader.read!("config/runtime.exs", env: env)
      assert config[:clay][ClayWeb.Endpoint][:http][:ip] == {127, 0, 0, 1}
      refute Keyword.has_key?(config[:clay], :mcp_token)
    end
  end

  test "explicit listener and MCP environment settings reach runtime configuration" do
    System.put_env(%{
      "CLAY_BIND_IP" => "0.0.0.0",
      "CLAY_MCP_TOKEN" => "configured-mcp-token",
      "CLAY_MCP_HOSTS" => "127.0.0.1:4747, clay.example",
      "CLAY_MCP_ORIGINS" => "https://clay.example"
    })

    config = Config.Reader.read!("config/runtime.exs", env: :prod)
    assert config[:clay][ClayWeb.Endpoint][:http][:ip] == {0, 0, 0, 0}
    assert config[:clay][:mcp_token] == "configured-mcp-token"
    assert config[:clay][:mcp_hosts] == ["127.0.0.1:4747", "clay.example"]
    assert config[:clay][:mcp_origins] == ["https://clay.example"]
  end
end
