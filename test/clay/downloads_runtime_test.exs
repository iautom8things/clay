defmodule Clay.DownloadsRuntimeTest do
  # shared: runtime configuration reads and changes the process environment
  use Clay.TestCase, async: false
  @moduletag area: :storage

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    variables = ~w(CLAY_DOWNLOAD_ORIGIN CLAY_DOWNLOAD_PORT PHX_HOST CLAY_ROLE PORT PHX_SERVER)
    previous = Map.new(variables, &{&1, System.get_env(&1)})
    System.put_env("CLAY_ROLE", "control")
    System.put_env("PHX_HOST", "app.clay.test")
    System.put_env("PORT", "4747")
    System.delete_env("CLAY_DOWNLOAD_PORT")
    System.delete_env("PHX_SERVER")

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)

    :ok
  end

  test "runtime loads a separate HTTPS download origin" do
    System.put_env("CLAY_DOWNLOAD_ORIGIN", "https://DOWNLOADS.CLAY.TEST/")
    config = Config.Reader.read!(@runtime, env: :test, target: :host)
    assert config[:clay][:download_origin] == "https://downloads.clay.test"
    assert config[:clay][ClayWeb.DownloadEndpoint][:http] == [ip: {127, 0, 0, 1}, port: 4748]
    refute config[:clay][ClayWeb.DownloadEndpoint][:server]
    System.put_env("PHX_SERVER", "true")
    config = Config.Reader.read!(@runtime, env: :test, target: :host)
    assert config[:clay][ClayWeb.DownloadEndpoint][:server]
  end

  test "runtime rejects the app host, plaintext, credentials and URL paths" do
    for origin <- [
          "https://app.clay.test",
          "https://APP.CLAY.TEST",
          "https://app.clay.test.",
          "http://downloads.clay.test",
          "https://user@downloads.clay.test",
          "https://downloads.clay.test/files",
          "https://downloads.clay.test?x=1",
          "https://downloads.clay.test#x"
        ] do
      System.put_env("CLAY_DOWNLOAD_ORIGIN", origin)

      assert_raise RuntimeError,
                   "CLAY_DOWNLOAD_ORIGIN must be an HTTPS origin on a separate host",
                   fn ->
                     Config.Reader.read!(@runtime, env: :test, target: :host)
                   end
    end
  end

  test "download port must match a distinct loopback service" do
    System.put_env("CLAY_DOWNLOAD_ORIGIN", "https://download.clay.test")

    for port <- ["4747", "0", "65536"] do
      System.put_env("CLAY_DOWNLOAD_PORT", port)

      assert_raise RuntimeError,
                   "CLAY_DOWNLOAD_PORT must be a distinct port from 1024 through 65535",
                   fn ->
                     Config.Reader.read!(@runtime, env: :test, target: :host)
                   end
    end

    System.put_env("CLAY_DOWNLOAD_PORT", "4758")
    config = Config.Reader.read!(@runtime, env: :test, target: :host)
    assert config[:clay][ClayWeb.DownloadEndpoint][:http] == [ip: {127, 0, 0, 1}, port: 4758]
  end
end
