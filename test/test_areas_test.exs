defmodule Clay.TestAreasTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag spec: "clay.test_suite.areas"

  alias Clay.TestAreas

  @tag :integration
  @tag spec: "clay.test_suite.suite_budget"
  test "the CI plan assigns every ExUnit file to exactly one runner" do
    assert {output, 0} = System.cmd("elixir", ["bin/test-plan.exs", "4", "--cold"])
    partitions = String.split(output, "\n", trim: true)
    assert length(partitions) == 4
    assert Enum.sort(String.split(output)) == Enum.sort(Path.wildcard("test/**/*_test.exs"))
  end

  test "UI styles and templates select only UI; shared and unknown executable paths run everything" do
    assert {:areas, [:ui]} = TestAreas.selection(["assets/css/ui.css"])
    assert {:areas, [:ui]} = TestAreas.selection(["lib/clay_web/live/project_live.html.heex"])
    assert {:areas, [:ui]} = TestAreas.selection(["lib/clay_web/live/user_live/login.html.heex"])
    assert {:areas, [:geometry]} = TestAreas.selection(["lib/clay/assembly/compose.ex"])
    assert {:areas, [:mcp]} = TestAreas.selection(["test/clay/mcp_tools_test.exs"])
    assert {:areas, []} = TestAreas.selection(["docs/DESIGN.md"])
    assert TestAreas.unit_ui_change?(["assets/css/ui.css"])
    assert TestAreas.unit_ui_change?(["lib/clay_web/live/project_live.html.heex"])
    refute TestAreas.unit_ui_change?(["assets/js/viewer.js"])
    refute TestAreas.unit_ui_change?(["test/clay_web/live/print_mode_test.exs"])

    for path <- [
          "test/support/areas.exs",
          "config/test.exs",
          "mix.exs",
          "mix.lock",
          "test/test_helper.exs",
          "lib/clay/new_subsystem.ex"
        ] do
      assert {:full, reason} = TestAreas.selection([path])
      assert reason =~ path
    end
  end

  test "parallel_args excludes integration by default for all areas and includes it when requested" do
    assert {:run, _, ["--only", "area:geometry", "--exclude", "integration"]} =
             TestAreas.parallel_args(["lib/clay/assembly/compose.ex"])

    assert {:run, _, ["--only", "area:geometry"]} =
             TestAreas.parallel_args(["lib/clay/assembly/compose.ex"], integration: true)

    assert {:run, _, ["--exclude", "integration"]} = TestAreas.parallel_args(["mix.exs"])
    assert {:run, _, []} = TestAreas.parallel_args(["mix.exs"], integration: true)
    assert {:skip, _} = TestAreas.parallel_args(["docs/DESIGN.md"])
  end

  test "ownership parsing preserves missing, unknown and duplicate area declarations" do
    for {declaration, expected} <- [
          {"", []},
          {"@moduletag area: :unknown", [:unknown]},
          {"@moduletag area: :ui\n@moduletag area: :agent", [:ui, :agent]}
        ] do
      source = "defmodule Example do\nuse ExUnit.Case\n#{declaration}\nend"
      assert [{"Example", ^expected}] = TestAreas.module_areas(source)
    end
  end

  test "legacy tool tags imply integration after ExUnit resolves inherited tags" do
    for tag <- [:openscad, :clay_py, :minio, :codex] do
      test = %ExUnit.Test{tags: %{tag => true}}
      classified = Clay.TestTiers.classify(%ExUnit.TestModule{tests: [test]})
      assert [%{tags: %{integration: true}}] = classified.tests
    end
  end
end
