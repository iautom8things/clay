defmodule Clay.CodexProbeTestHelper do
  import ExUnit.Assertions

  def warm do
    home = System.get_env("CODEX_HOME")
    Phoenix.PubSub.subscribe(Clay.PubSub, "codex:account")
    assert {:error, :pending} = Clay.Agent.Codex.AppServer.get()
    assert_receive {:codex_probe, ^home}, 5_000
    assert {:ok, _} = Clay.Agent.Codex.AppServer.get()
  end
end
