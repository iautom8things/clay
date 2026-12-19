defmodule Clay.AntigravityRuntimeTest do
  # shared: application config antigravity is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  alias Clay.Agent.Antigravity.Setup

  @moduletag :tmp_dir
  @moduletag spec: "agents.antigravity.isolation"
  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @vars ~w(CLAY_ROLE CLAY_LOCAL CLAY_HOSTED CLAY_WORKSPACE CLAY_ANTIGRAVITY_ROOT)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    config = Application.fetch_env(:clay, :antigravity)
    for key <- @vars, do: System.delete_env(key)
    System.put_env("CLAY_ROLE", "control")

    on_exit(fn ->
      Clay.FakeAgentCLI.restore_env([{:antigravity, config}])

      for {key, value} <- saved,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))
    end)
  end

  test "worktree servers get separate native profiles even with a workspace override", %{
    tmp_dir: tmp
  } do
    System.put_env("CLAY_WORKSPACE", Path.join(tmp, "custom-workspace"))

    commands =
      for name <- ~w(first second) do
        dir = Path.join(tmp, name)
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, ".git"), "gitdir: /unused/reference")
        config = runtime(dir)
        assert config[:root] == Path.join(dir, "tmp/antigravity")
        Application.put_env(:clay, :antigravity, Keyword.put(config, :cli, "/controlled/agy"))
        File.mkdir_p!(Setup.profile())

        File.write!(
          Path.join(Setup.profile(), "clay-state.json"),
          Jason.encode!(%{runtime: "cli"})
        )

        {_exe, ["-pa", _ebin, _script, payload], _env} = Setup.command("initialize", %{})
        args = Jason.decode!(payload)["args"]
        assert ("--gemini-dir=" <> Path.join(Setup.profile(), "cli-gemini")) in args
        args
      end

    [first, second] = commands

    assert Enum.find(first, &String.starts_with?(&1, "--app-data-dir=")) !=
             Enum.find(second, &String.starts_with?(&1, "--app-data-dir="))
  end

  test "the primary keeps its default profile and an explicit override wins", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, ".git"))
    assert runtime(tmp)[:root] == nil
    Application.put_env(:clay, :antigravity, runtime(tmp))
    assert Setup.root() == Path.expand("~/.clay/antigravity")
    File.rm_rf!(Path.join(tmp, ".git"))
    File.write!(Path.join(tmp, ".git"), "gitdir: /unused/reference")
    override = Path.join(tmp, "chosen-profile")
    System.put_env("CLAY_ANTIGRAVITY_ROOT", override)
    assert runtime(tmp)[:root] == override
  end

  defp runtime(dir) do
    File.cd!(dir, fn ->
      Config.Reader.read!(@runtime, env: :dev, target: :host)
      |> Keyword.fetch!(:clay)
      |> Keyword.get(:antigravity, [])
    end)
  end
end
