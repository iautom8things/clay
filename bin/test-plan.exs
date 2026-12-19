# Splits test files into N partitions of similar measured duration.
# Usage: elixir bin/test-plan.exs N [file ...]
# With no files, plans every test/**/*_test.exs. Prints one line per partition,
# files separated by spaces. Durations come from _build/test/timings/*.json,
# written by Clay.TimingsFormatter; an unmeasured file counts as two seconds.
Code.require_file("../test/support/test_areas.ex", __DIR__)

if match?(["--suites" | _], System.argv()) do
  [_ | areas] = System.argv()

  selected =
    if areas == [], do: Clay.TestAreas.all(), else: Enum.map(areas, &String.to_existing_atom/1)

  selected
  |> Enum.flat_map(&Map.get(Clay.TestAreas.definitions()[&1], :suites, []))
  |> Enum.uniq()
  |> Enum.each(&IO.puts/1)

  System.halt(0)
end

[n | args] = System.argv()
n = String.to_integer(n)
if n < 1, do: raise(ArgumentError, "PARTITIONS must be positive")

{opts, given, []} =
  OptionParser.parse(args, strict: [area: :keep, cold: :boolean, min_files: :integer])

areas = opts |> Keyword.get_values(:area) |> Enum.uniq()
unknown = areas -- Enum.map(Clay.TestAreas.all(), &Atom.to_string/1)
if unknown != [], do: raise(ArgumentError, "unknown areas: #{Enum.join(unknown, ", ")}")

files =
  if given == [],
    do: Path.wildcard("test/**/*_test.exs"),
    else:
      Enum.flat_map(given, fn file ->
        if File.dir?(file), do: Path.wildcard(Path.join(file, "**/*_test.exs")), else: [file]
      end)

files =
  if areas == [] do
    files
  else
    owned = Clay.TestAreas.test_files(Enum.map(areas, &String.to_existing_atom/1))

    Enum.filter(files, &(hd(String.split(&1, ":")) in owned)) ++
      ["test/test_areas_test.exs", "test/test_hygiene_test.exs"]
  end
  |> Enum.uniq()

# Baseline timings checked into git keep CI shards balanced while guaranteeing
# every runner picks the exact same partition for each file.
baseline =
  case File.read("test/support/timings.json") do
    {:ok, content} -> JSON.decode!(content)
    {:error, :enoent} -> %{}
  end

# All CI runners must choose the same partition for each file, regardless of
# which timings an individual runner has cached.
samples = if opts[:cold], do: [], else: Path.wildcard("_build/test/timings/*.json")

timings =
  samples
  |> Enum.map(&(&1 |> File.read!() |> JSON.decode!()))
  |> Enum.reduce(baseline, &Map.merge/2)

n =
  case opts[:min_files] do
    min when is_integer(min) and min > 0 ->
      min(n, max(1, div(length(files) + min - 1, min)))

    _ ->
      n
  end

files
|> Enum.map(fn file ->
  case Map.get(timings, file) do
    secs when is_number(secs) and secs > 0 -> {file, secs}
    _ -> {file, 2.0}
  end
end)
|> Enum.sort_by(fn {file, secs} -> {-secs, file} end)
|> Enum.reduce(List.duplicate({0.0, []}, n), fn {file, secs}, buckets ->
  [{total, list} | rest] = Enum.sort_by(buckets, fn {t, l} -> {t, length(l)} end)
  [{total + secs, [file | list]} | rest]
end)
|> Enum.each(fn {_total, list} -> IO.puts(Enum.join(list, " ")) end)
