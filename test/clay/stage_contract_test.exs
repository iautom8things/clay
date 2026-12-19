defmodule Clay.StageContractTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui
  @moduletag :integration

  alias Clay.Scene

  @tag spec: [
         "clay.stage.one_renderer",
         "clay.stage.feed_isolation",
         "clay.stage.context_restore",
         "clay.stage.no_idle_frames",
         "clay.perf_budgets.idle",
         "clay.scene.world_transform_chain"
       ]
  test "the Stage preserves scene transforms, isolates feed state and recovers without an idle loop" do
    scene =
      Scene.from_map(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "holder",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "holder.scad"},
            "transform" => %{"translate" => [100, 0, 0], "rotate" => [0, 0, 90]}
          },
          %{
            "id" => "part",
            "role" => "part",
            "source" => %{"type" => "scad", "file" => "part.scad"},
            "parent" => "holder",
            "anchor" => "pocket",
            "transform" => %{"translate" => [1, 2, 3]}
          }
        ]
      })

    anchors = %{
      "holder" => %{"pocket" => Scene.Math.from_transform(%{"translate" => [0, 0, 2.4]})}
    }

    matrix = Scene.world_matrix(scene, "part", anchors)

    {output, rc} =
      System.cmd("node", ["--test", "assets/viewer-test/stage.test.mjs"],
        env: [{"CLAY_STAGE_MATRIX", Jason.encode!(matrix)}],
        stderr_to_stdout: true
      )

    assert rc == 0, output
    assert output =~ "server scene matrices retain their world pose in the Stage"
  end
end
