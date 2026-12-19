defmodule Clay.Agent.Codex.AppServerTest do
  # shared: application config codex_app_server_binary, codex_app_server_probe, codex_app_server_ttl is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.Agent.Codex.AppServer

  @moduletag :tmp_dir
  @moduletag spec: "clay.agent_runtime.codex_probe"
  @binary Path.expand("../../fixtures/codex/app_server.py", __DIR__)

  setup %{tmp_dir: tmp} do
    home = System.get_env("CODEX_HOME")
    scenario = System.get_env("CODEX_PROBE_SCENARIO")

    originals =
      for key <- [:codex_app_server_binary, :codex_app_server_probe, :codex_app_server_ttl],
          do: {key, Application.fetch_env(:clay, key)}

    System.put_env("CODEX_HOME", tmp)
    Application.put_env(:clay, :codex_app_server_binary, @binary)

    on_exit(fn ->
      if home, do: System.put_env("CODEX_HOME", home), else: System.delete_env("CODEX_HOME")

      if scenario,
        do: System.put_env("CODEX_PROBE_SCENARIO", scenario),
        else: System.delete_env("CODEX_PROBE_SCENARIO")

      Clay.FakeAgentCLI.restore_env(originals)
    end)

    :ok
  end

  test "reads frames and answers server requests" do
    for scenario <- ["ok", "request", "missing_limits", "signed_out", "api_key"] do
      System.put_env("CODEX_PROBE_SCENARIO", scenario)
      assert {:ok, data} = AppServer.probe(binary: @binary)
      assert [%{"model" => "test-model"}] = data.models
      assert is_nil(data.account) == (scenario == "signed_out")
      assert is_nil(data.limits) == scenario in ["missing_limits", "signed_out", "api_key"]
    end
  end

  test "reports missing binary and timeout", %{tmp_dir: tmp} do
    assert {:error, :missing_binary} = AppServer.probe(binary: "/missing/codex")
    System.put_env("CODEX_PROBE_SCENARIO", "timeout")
    assert {:error, :timeout} = AppServer.probe(binary: @binary, timeout: 1_000)
    assert File.read!(Path.join(tmp, "timeout-reached")) == "initialize"
    System.put_env("CODEX_PROBE_SCENARIO", "rate_timeout")
    # The deadline must outlast startup and the handshake so it fires at the rate-limit read.
    assert {:error, :timeout} = AppServer.probe(binary: @binary, timeout: 2_000)
    assert File.read!(Path.join(tmp, "rate_timeout-reached")) == "account/rateLimits/read"
    System.put_env("CODEX_PROBE_SCENARIO", "rate_closed")
    assert {:error, :closed} = AppServer.probe(binary: @binary)
  end

  test "signed-out and API-key errors retain the account and model list", %{tmp_dir: tmp} do
    for {scenario, label} <- [
          {"signed_out", "Signed out. Run codex login in a terminal."},
          {"api_key", "API key"}
        ] do
      home = Path.join(tmp, scenario)
      System.put_env("CODEX_HOME", home)
      System.put_env("CODEX_PROBE_SCENARIO", scenario)
      Clay.CodexProbeTestHelper.warm()
      assert AppServer.account_label() == label
      assert AppServer.usage().payer == if(scenario == "api_key", do: :api_key, else: nil)
      assert [%{id: "test-model"}] = Clay.Agent.Catalog.models("codex")
      assert AppServer.plan() == nil
    end
  end

  test "provider default does not hide a profile or overwrite configured effort", %{tmp_dir: home} do
    Clay.CodexProbeTestHelper.warm()
    project = %Clay.Project{slug: "probe", dir: home, agent_backend: "codex"}
    File.write!(Path.join(home, "config.toml"), "profile = \"work\"\n")
    assert Clay.Agent.Catalog.default_label(project) == "Default"
    File.write!(Path.join(home, "config.toml"), "model_reasoning_effort = \"high\"\n")
    assert Clay.Agent.Catalog.default_label(project) == "Default (Test Model · High)"
  end

  test "cache call timeout returns an error instead of exiting" do
    :sys.suspend(AppServer)

    try do
      assert {:error, :timeout} = AppServer.get()
    after
      :sys.resume(AppServer)
      _ = :sys.get_state(AppServer)
    end
  end

  test "refresh returns before a stalled probe finishes", %{tmp_dir: home} do
    caller = self()

    Application.put_env(:clay, :codex_app_server_probe, fn _opts ->
      send(caller, {:started, self()})

      receive do
        :release -> {:ok, %{account: nil, limits: nil, models: []}}
      end
    end)

    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    start_supervised!({Task, fn -> send(caller, {:refresh_returned, AppServer.refresh()}) end})
    assert_receive {:started, probe}, 1_000
    on_exit(fn -> send(probe, :release) end)
    assert_receive {:refresh_returned, :ok}, 1_000
    send(probe, :release)
    assert_receive {:codex_probe, ^home}, 5_000
  end

  test "a cold read returns pending while a probe is stalled", %{tmp_dir: home} do
    caller = self()

    Application.put_env(:clay, :codex_app_server_probe, fn _opts ->
      send(caller, {:started, self()})

      receive do
        :release -> {:ok, %{account: nil, limits: nil, models: []}}
      end
    end)

    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    start_supervised!({Task, fn -> send(caller, {:read_returned, AppServer.get()}) end})
    assert_receive {:started, probe}, 1_000
    on_exit(fn -> send(probe, :release) end)
    assert_receive {:read_returned, {:error, :pending}}, 1_000
    send(probe, :release)
    assert_receive {:codex_probe, ^home}, 5_000
  end

  test "cold and expired reads and turn refreshes never wait for a probe", %{tmp_dir: home} do
    caller = self()
    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    Application.put_env(:clay, :codex_app_server_ttl, 0)

    Application.put_env(:clay, :codex_app_server_probe, fn opts ->
      send(caller, {:started, self(), opts[:home]})

      receive do
        :release -> AppServer.probe(opts)
      end
    end)

    assert {:error, :pending} = AppServer.get()
    assert_receive {:started, first, ^home}
    assert {:error, :pending} = AppServer.get()
    assert :ok = AppServer.refresh()
    _ = :sys.get_state(AppServer)
    refute_receive {:started, _, ^home}, 50
    send(first, :release)
    assert_receive {:codex_probe, ^home}, 5_000

    assert {:ok, %{account: %{"type" => "chatgpt"}}} = AppServer.get()
    assert_receive {:started, second, ^home}
    assert AppServer.account_label() == "ChatGPT · plus"

    assert %{payer: :plan, plan: %{window: "weekly", used_percent: 76, resets_at: %DateTime{}}} =
             AppServer.usage()

    assert :ok = AppServer.refresh()
    _ = :sys.get_state(AppServer)
    refute_receive {:started, _, ^home}, 50
    send(second, :release)
    assert_receive {:codex_probe, ^home}, 5_000
  end

  test "an existing file that cannot execute reports launch_failed", %{tmp_dir: tmp} do
    binary = Path.join(tmp, "not-executable")
    File.write!(binary, "fixture")
    File.chmod!(binary, 0o600)
    assert {:error, :launch_failed} = AppServer.probe(binary: binary)
  end

  test "a crashed cache probe reports probe_failed", %{tmp_dir: home} do
    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    Application.put_env(:clay, :codex_app_server_probe, fn _ -> exit(:kill) end)
    assert {:error, :pending} = AppServer.get()
    assert_receive {:codex_probe, ^home}, 5_000
    assert {:error, :probe_failed} = AppServer.get()
  end

  test "an initialize error reports server_error" do
    System.put_env("CODEX_PROBE_SCENARIO", "server_error")
    assert {:error, :server_error} = AppServer.probe(binary: @binary)
  end
end
