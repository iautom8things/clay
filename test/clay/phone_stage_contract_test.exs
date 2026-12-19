defmodule Clay.PhoneStageContractTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui
  @moduletag :integration

  # The shell's .Viewport hook holds a phone's Talk sheet at peek while Multicam
  # says a round is on the stage. Both halves run in node.
  @tag spec: "agents.proposals_multicam.phone_stage"
  test "a round on a phone's stage rests Talk at peek and lets it go when the round leaves" do
    {output, rc} =
      System.cmd(
        "node",
        [
          "--test",
          "assets/viewer-test/sheet-holds.test.mjs",
          "assets/viewer-test/multicam.test.mjs"
        ],
        stderr_to_stdout: true
      )

    assert rc == 0, output
  end
end
