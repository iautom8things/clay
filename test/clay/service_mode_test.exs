defmodule Clay.ServiceModeTest do
  # shared: application config local_service is global
  use Clay.TestCase, async: false
  @moduletag area: :runner

  @config Path.expand("../../config/config.exs", __DIR__)
  @moduletag :tmp_dir

  setup do
    previous = Map.new(~w(CLAY_SERVICE XPC_SERVICE_NAME), &{&1, System.get_env(&1)})
    System.delete_env("CLAY_SERVICE")
    System.delete_env("XPC_SERVICE_NAME")

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)
  end

  @tag spec: "clay.local_service.mode"
  test "only the installed primary service is detected automatically", %{tmp_dir: tmp} do
    {primary, worktree} = checkouts(tmp)

    refute Clay.MixProject.local_service?(primary)
    System.put_env("XPC_SERVICE_NAME", "com.iautom8things.clay")
    assert Clay.MixProject.local_service?(primary)
    refute Clay.MixProject.local_service?(worktree)
    System.put_env("CLAY_SERVICE", "true")
    assert Clay.MixProject.local_service?(worktree)
    System.put_env("CLAY_SERVICE", "false")
    refute Clay.MixProject.local_service?(primary)
  end

  @tag spec: "clay.local_service.mode"
  test "service and interactive dev use different build caches and compiler options" do
    previous = Mix.env()
    Mix.env(:dev)

    try do
      System.put_env("CLAY_SERVICE", "true")
      assert Clay.MixProject.project()[:build_path] == "_build/service"
      assert Clay.MixProject.project()[:listeners] == []
      config = config()
      endpoint = config[:clay][ClayWeb.Endpoint]
      refute endpoint[:code_reloader]
      refute endpoint[:debug_errors]
      assert endpoint[:watchers] == []
      refute endpoint[:live_reload]
      assert endpoint[:cache_static_manifest] == "priv/static/cache_manifest.json"

      for key <- [:debug_heex_annotations, :debug_attributes, :enable_expensive_runtime_checks],
          do: refute(config[:phoenix_live_view][key])

      assert config[:clay][:local_owner]
      assert config[:clay][:claude_transport] == :sdk
      assert config[:clay][:codex_transport] == :app_server

      System.put_env("CLAY_SERVICE", "false")
      assert Clay.MixProject.project()[:build_path] == "_build"
      assert Clay.MixProject.project()[:listeners] == [Phoenix.CodeReloader]
      config = config()
      endpoint = config[:clay][ClayWeb.Endpoint]
      assert endpoint[:code_reloader]
      assert endpoint[:debug_errors]
      assert Keyword.has_key?(endpoint[:watchers], :esbuild)
      assert endpoint[:live_reload][:patterns] != []
      assert config[:phoenix_live_view][:debug_heex_annotations]
      assert config[:phoenix_live_view][:debug_attributes]
    after
      Mix.env(previous)
    end
  end

  @tag spec: "clay.local_service.logging"
  test "primary service and worktree previews rotate separate logs", %{tmp_dir: tmp} do
    {primary, worktree} = checkouts(tmp)
    System.put_env("XPC_SERVICE_NAME", "com.iautom8things.clay")
    primary_config = config(primary)
    assert primary_config[:clay][:local_service]
    assert primary_config[:clay][Clay.ServiceLog][:path] == Path.expand("~/Library/Logs/clay.log")

    System.put_env("CLAY_SERVICE", "true")
    worktree_config = config(worktree)
    assert worktree_config[:clay][:local_service]
    assert worktree_config[:clay][Clay.ServiceLog][:path] == Path.join(worktree, "tmp/clay.log")
  end

  @tag spec: "clay.local_service.logging"
  test "service logs at info with date and time and owns the rotation child" do
    System.put_env("CLAY_SERVICE", "true")
    config = config()
    assert config[:logger][:level] == :info
    assert config[:logger][:default_formatter][:format] == "$date $time [$level] $message\n"

    previous = Application.fetch_env(:clay, :local_service)

    try do
      Application.put_env(:clay, :local_service, true)
      children = Clay.Application.children(:control)
      assert Clay.ServiceLog in children

      assert Enum.any?(children, fn
               {Clay.RuntimeRecovery, opts} -> opts[:name] == Clay.RuntimeRecovery
               _ -> false
             end)

      index = fn module ->
        Enum.find_index(children, fn child ->
          case child do
            {^module, _} -> true
            ^module -> true
            _ -> false
          end
        end)
      end

      assert index.(Clay.Proposals.Queue) < index.(Clay.RuntimeRecovery)
      assert index.(Clay.RuntimeRecovery) < index.(ClayWeb.Endpoint)
      Application.put_env(:clay, :local_service, false)
      refute Clay.ServiceLog in Clay.Application.children(:control)
    after
      case previous do
        {:ok, value} -> Application.put_env(:clay, :local_service, value)
        :error -> Application.delete_env(:clay, :local_service)
      end
    end
  end

  defp config, do: Config.Reader.read!(@config, env: :dev, target: :host)

  defp config(checkout) do
    File.mkdir_p!(Path.join(checkout, "config"))
    dev_config = Path.join(checkout, "config/dev.exs")
    File.cp!(Path.join(Path.dirname(@config), "dev.exs"), dev_config)
    Config.Reader.read!(dev_config, env: :dev, target: :host)
  end

  defp checkouts(tmp) do
    primary = Path.join(tmp, "primary")
    worktree = Path.join(tmp, "worktree")
    File.mkdir_p!(Path.join(primary, ".git"))
    File.mkdir_p!(worktree)
    File.write!(Path.join(worktree, ".git"), "gitdir: elsewhere")
    {primary, worktree}
  end
end
