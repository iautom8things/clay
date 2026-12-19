defmodule Clay.KillSwitchRestartTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :integration
  @tag timeout: to_timeout(minute: 2)

  test "slow and expired dispatches are contained and a full control restart keeps admission closed" do
    uri = URI.parse(Application.fetch_env!(:clay, Clay.Repo)[:url])
    database = URI.to_string(%{uri | path: uri.path <> "_kill_switch_restart"})

    {output, status} =
      System.cmd(
        "mix",
        ["run", "--no-compile", "--no-start", "test/support/kill_switch_restart.exs"],
        env: [
          {"MIX_ENV", "test"},
          {"TEST_DATABASE_URL", database},
          {"CLAY_ROLE", "control"},
          {"CLAY_HOSTED", "false"}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "SANDBOX RESTART VERIFIED"
    assert output =~ "SLOW DISPATCH CONTAINED"
    assert output =~ "EXPIRED DISPATCH TRANSACTION CONTAINED"
    assert output =~ "KILL SWITCH RACE AND RESTART VERIFIED"
  end
end
