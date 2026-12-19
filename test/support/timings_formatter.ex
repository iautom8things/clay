defmodule Clay.TimingsFormatter do
  @moduledoc """
  Records each test file's wall time to `_build/test/timings/PARTITION.json`.

  `bin/test-parallel` reads every timings file to split the next run across
  partitions by measured time instead of module-name hash. Per-test measurements
  live in `details/PARTITION.json` for comparing individual cuts.

  Non-integration tests must finish within 40 seconds. The suite warns from
  32 seconds. Use `@tag slow: "specific reason"` for a necessary longer test.
  """
  use GenServer

  @test_budget_seconds 40

  @impl GenServer
  def init(_opts), do: {:ok, %{modules: %{}, tests: [], starts: %{}, wall: %{}}}

  @impl GenServer
  def handle_cast({:module_started, module}, acc) do
    {:noreply,
     %{acc | starts: Map.put(acc.starts, module.name, System.monotonic_time(:microsecond))}}
  end

  @impl GenServer
  def handle_cast(
        {:module_finished, %ExUnit.TestModule{file: file, tests: tests, name: name}},
        acc
      ) do
    micros = Enum.reduce(tests, 0, &(&1.time + &2))
    modules = Map.update(acc.modules, Path.relative_to_cwd(file), micros, &(&1 + micros))
    elapsed = System.monotonic_time(:microsecond) - Map.fetch!(acc.starts, name)
    wall = Map.update(acc.wall, Path.relative_to_cwd(file), elapsed, &(&1 + elapsed))
    {:noreply, %{acc | modules: modules, wall: wall}}
  end

  def handle_cast({:test_finished, test}, acc) do
    row = %{
      file: Path.relative_to_cwd(test.tags.file),
      name: to_string(test.name),
      line: test.tags.line,
      integration: Map.get(test.tags, :integration, false),
      slow: Map.get(test.tags, :slow),
      seconds: test.time / 1_000_000,
      status: if(is_nil(test.state), do: "passed", else: test.state |> elem(0) |> to_string())
    }

    {:noreply, %{acc | tests: [row | acc.tests]}}
  end

  def handle_cast({:suite_finished, _times}, acc) do
    dir =
      if System.get_env("CLAY_TEST_FILTERED") == "true",
        do: Path.expand("_build/test/timings/filtered"),
        else: Path.expand("_build/test/timings")

    File.mkdir_p!(dir)

    seconds =
      Map.new(acc.modules, fn {file, micros} -> {file, Float.round(micros / 1_000_000, 2)} end)

    partition = System.get_env("MIX_TEST_PARTITION", "0")
    File.write!(Path.join(dir, "#{partition}.json"), JSON.encode!(seconds))
    details = Path.join(dir, "details")
    File.mkdir_p!(details)
    File.write!(Path.join(details, "#{partition}.json"), JSON.encode!(Enum.reverse(acc.tests)))
    wall = Map.new(acc.wall, fn {file, micros} -> {file, Float.round(micros / 1_000_000, 4)} end)
    File.mkdir_p!(Path.join(details, "modules"))
    File.write!(Path.join([details, "modules", "#{partition}.json"]), JSON.encode!(wall))
    enforce_budget(acc.tests)
    {:noreply, acc}
  end

  def handle_cast(_event, acc), do: {:noreply, acc}

  defp enforce_budget(tests) do
    offenders =
      tests
      |> Enum.filter(&(&1.status in ["passed", "failed"]))
      |> Enum.sort_by(& &1.seconds, :desc)
      |> Enum.flat_map(fn test ->
        cond do
          test.slow != nil and not (is_binary(test.slow) and String.trim(test.slow) != "") ->
            [{test, "FAIL", "slow tag must be a nonempty reason string"}]

          test.integration or is_binary(test.slow) ->
            []

          test.seconds > @test_budget_seconds ->
            [{test, "FAIL", "exceeds #{@test_budget_seconds}s per-test budget"}]

          test.seconds >= @test_budget_seconds * 0.8 ->
            [{test, "WARN", "at or above 80% of #{@test_budget_seconds}s per-test budget"}]

          true ->
            []
        end
      end)

    for {test, level, reason} <- offenders do
      IO.puts(
        "Test budget #{level}: #{test.file}:#{test.line} #{test.name} (#{test.seconds}s): #{reason}"
      )
    end

    if Enum.any?(offenders, fn {_, level, _} -> level == "FAIL" end) do
      # Match ExUnit's exit hook: keep formatter output and other cleanup hooks intact.
      System.at_exit(fn _ -> exit({:shutdown, 1}) end)
    end
  end
end
