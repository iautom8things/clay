defmodule Clay.MeshStoreContractTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui
  @moduletag :integration

  @tag spec: [
         "clay.stage.worker_facet_order",
         "clay.stage.hash_resources",
         "clay.perf_budgets.resource_accounting"
       ]
  test "worker meshes preserve facets, share content and release CPU and GPU allocations" do
    {output, rc} =
      System.cmd("node", ["--test", "assets/viewer-test/mesh-store.test.mjs"],
        stderr_to_stdout: true
      )

    assert rc == 0, output
  end
end
