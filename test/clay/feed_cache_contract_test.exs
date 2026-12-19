defmodule Clay.FeedCacheContractTest do
  use Clay.TestCase, async: true
  @moduletag area: :ui
  @moduletag :integration

  @tag spec: [
         "clay.stage.resident_views",
         "clay.stage.primary_modes",
         "clay.stage.feed_isolation",
         "clay.stage.hash_resources",
         "clay.stage.context_restore",
         "clay.stage.one_renderer",
         "clay.perf_budgets.resource_accounting",
         "clay.drafting_views.live_updates"
       ]
  test "resident feeds isolate geometry, survive eviction and release phone CPU copies" do
    {output, rc} =
      System.cmd("node", ["--test", "assets/viewer-test/feed-cache.test.mjs"],
        stderr_to_stdout: true
      )

    assert rc == 0, output
  end
end
