defmodule Clay.TimingsFormatterTest do
  use Clay.TestCase, async: true
  @moduletag area: :runner
  @moduletag :tmp_dir

  @formatter Path.expand("support/timings_formatter.ex", __DIR__)
  @suite_budget Path.expand("../bin/test-budget.exs", __DIR__)

  @tag spec: "clay.test_suite.test_budget"
  test "over-budget tests fail a filtered run and name the test and duration", %{tmp_dir: dir} do
    {output, code} = format(dir, [%{seconds: 40.01}], true)
    assert code == 1
    assert output =~ "Test budget FAIL: test/example_test.exs:7 test example (40.01s)"
    assert File.exists?(Path.join(dir, "_build/test/timings/filtered/details/0.json"))
  end

  @tag spec: "clay.test_suite.test_budget"
  test "a microsecond overrun keeps its precision through recording and enforcement", %{
    tmp_dir: dir
  } do
    {:ok, state} = Clay.TimingsFormatter.init([])

    test = %ExUnit.Test{
      name: :"test example",
      tags: %{file: "test/example_test.exs", line: 7},
      time: 40_000_001
    }

    assert {:noreply, %{tests: [row]}} =
             Clay.TimingsFormatter.handle_cast({:test_finished, test}, state)

    assert row.seconds == 40.000001
    {output, 1} = format(dir, [%{seconds: row.seconds}])
    assert output =~ "40.000001s"
  end

  @tag spec: "clay.test_suite.test_budget"
  test "80 percent warns on a passing run and the limit itself still passes", %{tmp_dir: dir} do
    {output, 0} = format(dir, [%{seconds: 32}, %{seconds: 40}, %{seconds: 31.99}])
    assert length(Regex.scan(~r/Test budget WARN:/, output)) == 2
    refute output =~ "FAIL"
    refute output =~ "31.99s"
  end

  @tag spec: "clay.test_suite.test_budget"
  test "integration and reasoned slow tests are exempt, but a bare slow tag fails", %{
    tmp_dir: dir
  } do
    {output, 0} =
      format(dir, [
        %{seconds: 90, integration: true},
        %{seconds: 90, slow: "measures the production deadline"}
      ])

    refute output =~ "Test budget"

    {output, 1} = format(dir, [%{seconds: 0.01, slow: true}, %{seconds: 0.01, slow: "  "}])
    assert length(Regex.scan(~r/Test budget FAIL:/, output)) == 2
    assert length(Regex.scan(~r/slow tag must be a nonempty reason string/, output)) == 2
  end

  @tag spec: "clay.test_suite.suite_budget"
  test "suite budget fails after the line and prints only the 15 slowest files", %{tmp_dir: dir} do
    timings = Path.join(dir, "_build/test/timings")
    File.mkdir_p!(timings)

    File.write!(
      Path.join(timings, "1.json"),
      JSON.encode!(Map.new(1..17, &{"test/file_#{&1}.exs", &1}))
    )

    assert {"", 0} = System.cmd("elixir", [@suite_budget, "900", "900"], cd: dir)
    {output, 1} = System.cmd("elixir", [@suite_budget, "901", "900"], cd: dir)
    assert output =~ "Suite budget FAIL: 901s exceeds TEST_BUDGET_SECONDS=900s"
    assert output =~ "17.0s  test/file_17.exs"
    assert output =~ "3.0s  test/file_3.exs"
    refute output =~ "test/file_2.exs"
    assert length(Regex.scan(~r/  test\/file_/, output)) == 15
  end

  defp format(dir, rows, filtered \\ false) do
    script = """
    Code.require_file(#{inspect(@formatter)})
    {:ok, formatter} = GenServer.start_link(Clay.TimingsFormatter, [])
    for row <- #{inspect(rows)} do
      tags = Map.merge(%{file: "test/example_test.exs", line: 7}, Map.drop(row, [:seconds]))
      test = %ExUnit.Test{name: :"test example", tags: tags, time: round(row.seconds * 1_000_000)}
      GenServer.cast(formatter, {:test_finished, test})
    end
    GenServer.cast(formatter, {:suite_finished, %{}})
    :sys.get_state(formatter)
    """

    System.cmd("elixir", ["-e", script],
      cd: dir,
      env: [{"CLAY_TEST_FILTERED", to_string(filtered)}, {"MIX_TEST_PARTITION", "0"}],
      stderr_to_stdout: true
    )
  end
end
