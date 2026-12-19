# Suite budget is independent of the hang watchdog. Read only full-run timings.
[elapsed, budget] = Enum.map(System.argv(), &String.to_integer/1)

if elapsed > budget do
  IO.puts("Suite budget FAIL: #{elapsed}s exceeds TEST_BUDGET_SECONDS=#{budget}s")
  IO.puts("15 slowest files from _build/test/timings (summed test seconds):")

  Path.wildcard("_build/test/timings/*.json")
  |> Enum.flat_map(&(File.read!(&1) |> JSON.decode!() |> Enum.to_list()))
  |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  |> Enum.map(fn {file, seconds} -> {file, Enum.sum(seconds)} end)
  |> Enum.sort_by(&elem(&1, 1), :desc)
  |> Enum.take(15)
  |> Enum.each(fn {file, seconds} -> IO.puts("  #{Float.round(seconds / 1, 2)}s  #{file}") end)

  System.halt(1)
end
