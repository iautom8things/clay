defmodule Clay.Agent.CodexTest do
  # shared: application config local, claude_transport, codex_transport is global
  use Clay.TestCase, async: false
  @moduletag area: :agent
  @moduletag :integration

  alias Clay.Agent.{Claude, Codex}
  alias Clay.Project

  setup do
    originals =
      for key <- [:local, :claude_transport, :codex_transport],
          do: {key, Application.fetch_env(:clay, key)}

    on_exit(fn -> Clay.FakeAgentCLI.restore_env(originals) end)
    :ok
  end

  test "Mac owner mode omits the openscad stub and Main read-only rules, and a proposal fork keeps its own" do
    Application.put_env(:clay, :local, false)

    {:ok, {_exe, args, env}} =
      Codex.command(%Project{slug: "probe", dir: System.tmp_dir!()}, "hi", nil, [])

    refute "allow_login_shell=false" in args
    assert ~s(sandbox_mode="danger-full-access") in args
    refute Enum.any?(args, &String.contains?(&1, "default_permissions=\"clay\""))
    {"PATH", path} = List.keyfind(env, "PATH", 0)
    refute String.starts_with?(path, Application.app_dir(:clay, "priv/agent/bin"))

    # Proposal forks in owner mode keep workspace isolation without marking Main read-only.
    proposal = %Project{
      slug: "probe_fork",
      dir: System.tmp_dir!(),
      parent_id: Ecto.UUID.generate()
    }

    {:ok, {_exe, fork_args, _env}} = Codex.command(proposal, "hi", nil, [])
    assert ~s(sandbox_mode="workspace-write") in fork_args
    assert Enum.any?(fork_args, &String.contains?(&1, "default_permissions=\"clay\""))

    assert Enum.any?(
             fork_args,
             &String.contains?(&1, ~s(":workspace_roots"={"."="write"}))
           )
  end

  test "owner mode allows :app_server and :sdk transports even in packaged local mode" do
    Application.put_env(:clay, :claude_transport, :sdk)
    Application.put_env(:clay, :codex_transport, :app_server)

    for local <- [false, true] do
      Application.put_env(:clay, :local, local)
      assert Claude.transport() == :sdk
      assert Codex.transport() == :app_server
    end
  end

  test "an agent may print 512 MiB in lines of up to 64 MiB" do
    assert Clay.Process.agent_output() == 512 * 1024 * 1024
    assert Clay.Process.agent_line() == 64 * 1024 * 1024
  end
end
