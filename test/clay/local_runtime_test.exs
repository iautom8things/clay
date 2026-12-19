defmodule Clay.LocalRuntimeTest do
  # shared: application config local is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @prod Path.expand("../../config/prod.exs", __DIR__)
  @env_vars ~w(CLAY_LOCAL CLAY_LOCAL_URL CLAY_HOSTED CLAY_ROLE DATABASE_URL SECRET_KEY_BASE
               CLAY_MAIL_FROM CLAY_CHATGPT_FILE CLAY_LOCAL_ACCEPTANCE CLAY_CHATGPT_ISSUER
               CLAY_CHATGPT_API_URL CLAY_CHATGPT_MODEL CLAY_BUNDLED_PLUGINS_DIR
               CLAY_BYO_KMS_KEY_ID AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
               AWS_SESSION_TOKEN)

  setup do
    previous = Map.new(@env_vars, &{&1, System.get_env(&1)})

    for name <- @env_vars, do: System.delete_env(name)
    System.put_env("CLAY_LOCAL", "true")
    System.put_env("CLAY_HOSTED", "false")
    System.put_env("CLAY_LOCAL_URL", "http://127.0.0.1:4848")
    System.put_env("DATABASE_URL", "ecto://postgres:postgres@postgres/clay")
    System.put_env("SECRET_KEY_BASE", String.duplicate("local", 16))
    System.put_env("CLAY_BUNDLED_PLUGINS_DIR", "/opt/clay/plugins")

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)
  end

  test "Clay Local is an unhosted control plane on loopback HTTP with a plain local database" do
    clay = read()

    assert clay[:local]
    refute clay[:hosted]
    assert clay[:local_owner]
    refute clay[:screen_chat]
    assert clay[:agent_backends] == ["codex"]
    assert clay[Clay.Mailer][:adapter] == Swoosh.Adapters.Local
    assert clay[Clay.Repo][:url] == "ecto://postgres:postgres@postgres/clay"
    refute Keyword.has_key?(clay[Clay.Repo], :ssl)
    assert clay[:chatgpt][:file] == "/work/local/chatgpt.json"
    # Not hosted, so the registry reads plugins_dir: the image's plugins, not the build tree's.
    assert clay[:plugins_dir] == "/opt/clay/plugins"
    assert clay[:bundled_plugins_dir] == "/opt/clay/plugins"

    endpoint = clay[ClayWeb.Endpoint]
    assert endpoint[:url] == [scheme: "http", host: "127.0.0.1", port: 4848]
    assert endpoint[:check_origin] == ["http://127.0.0.1:4848", "http://localhost:4848"]
  end

  test "production without CLAY_LOCAL stays hosted and keeps database TLS" do
    System.delete_env("CLAY_LOCAL")
    System.put_env("CLAY_MAIL_FROM", "hello@example.com")
    clay = read()

    refute clay[:local]
    assert clay[:hosted]
    assert clay[:screen_chat]
    assert clay[Clay.Repo][:ssl][:verify] == :verify_peer
  end

  test "Clay Local signs BYO KMS with the environment's keys and never polls IMDS" do
    System.put_env(%{
      "CLAY_BYO_KMS_KEY_ID" => "alias/clay-byo",
      "AWS_REGION" => "us-east-1",
      "AWS_ACCESS_KEY_ID" => "AKIDLOCAL",
      "AWS_SECRET_ACCESS_KEY" => "local-secret"
    })

    clay = read()

    assert clay[:byo_kms][:credentials] == [
             access_key_id: "AKIDLOCAL",
             secret_access_key: "local-secret",
             token: nil
           ]

    refute Keyword.has_key?(clay, Clay.AWS.InstanceRole)
  end

  test "Clay Local refuses hosted mode, other roles and a URL not on 127.0.0.1" do
    only_control = "CLAY_LOCAL runs only the control role, with CLAY_HOSTED unset or false"
    loopback = "CLAY_LOCAL_URL must be http://127.0.0.1:<port>, like http://127.0.0.1:4747"

    # It is also Sign in with ChatGPT's redirect URI, which must not say localhost.
    for {name, value, message} <- [
          {"CLAY_HOSTED", "true", only_control},
          {"CLAY_ROLE", "worker", only_control},
          {"CLAY_LOCAL_URL", "http://clay.example.com:4747", loopback},
          {"CLAY_LOCAL_URL", "https://127.0.0.1:4747", loopback},
          {"CLAY_LOCAL_URL", "http://localhost:4747", loopback}
        ] do
      previous = System.get_env(name)
      System.put_env(name, value)
      assert_raise RuntimeError, message, fn -> read() end
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end
  end

  test "only the local acceptance run can point the plan's tokens at another issuer or API" do
    System.put_env("CLAY_CHATGPT_ISSUER", "http://issuer.example")
    System.put_env("CLAY_CHATGPT_API_URL", "http://api.example/v1")
    System.put_env("CLAY_CHATGPT_MODEL", "gpt-test")

    chatgpt = read()[:chatgpt]
    assert chatgpt[:model] == "gpt-test"
    refute Keyword.has_key?(chatgpt, :issuer)
    refute Keyword.has_key?(chatgpt, :api_url)

    System.put_env("CLAY_LOCAL_ACCEPTANCE", "true")
    chatgpt = read()[:chatgpt]
    assert chatgpt[:issuer] == "http://issuer.example"
    assert chatgpt[:api_url] == "http://api.example/v1"
  end

  test "the HTTPS redirect exempts Clay Local and nothing else" do
    force_ssl =
      @prod |> Config.Reader.read!(env: :prod) |> get_in([:clay, ClayWeb.Endpoint, :force_ssl])

    assert {:conn, {Clay.Local, :plain_http?, []}} in force_ssl[:exclude]

    previous = Application.get_env(:clay, :local)
    on_exit(fn -> Application.put_env(:clay, :local, previous) end)
    Application.put_env(:clay, :local, false)
    refute Clay.Local.plain_http?(%Plug.Conn{})
    Application.put_env(:clay, :local, true)
    assert Clay.Local.plain_http?(%Plug.Conn{})
  end

  defp read,
    do: @runtime |> Config.Reader.read!(env: :prod, target: :host) |> Keyword.fetch!(:clay)
end
