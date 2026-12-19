defmodule Clay.TestAreas do
  @moduledoc "Shared source/test ownership for the affected runner and its guard."
  @external_resource Path.expand("areas.exs", __DIR__)
  @areas Code.eval_file(Path.expand("areas.exs", __DIR__)) |> elem(0)

  def all, do: @areas |> Map.keys() |> Enum.sort()
  def definitions, do: @areas

  @exact Enum.reduce(@areas, %{}, fn {area, %{source: source, tests: tests}}, acc ->
           Enum.reduce(source ++ tests, acc, fn pattern, acc ->
             if String.ends_with?(pattern, "/**"),
               do: acc,
               else: Map.update(acc, pattern, [area], &Enum.uniq(&1 ++ [area]))
           end)
         end)
  @prefixes for {area, %{source: source, tests: tests}} <- @areas,
                pattern <- source ++ tests,
                String.ends_with?(pattern, "/**"),
                do: {area, String.trim_trailing(pattern, "**")}

  def for_path(path) do
    prefixes = for {area, prefix} <- @prefixes, String.starts_with?(path, prefix), do: area
    Enum.sort(Enum.uniq(Map.get(@exact, path, []) ++ prefixes))
  end

  def test_files(areas) do
    for area <- areas,
        pattern <- Map.fetch!(@areas, area).tests,
        file <- Path.wildcard(pattern),
        uniq: true,
        do: file
  end

  def unit_ui_change?(paths) do
    Enum.all?(paths, fn path ->
      String.starts_with?(path, ["assets/css/", "lib/clay_web/components/", "lib/clay_web/live/"])
    end)
  end

  def parallel_args(paths, opts \\ []) do
    include_integration? = Keyword.get(opts, :integration, false)
    exclude = if include_integration?, do: [], else: ["--exclude", "integration"]

    case selection(paths) do
      {:full, why} ->
        {:run, "Full suite: #{why}", exclude}

      {:areas, []} ->
        why = if paths == [], do: "no changed paths", else: "documentation only"
        {:skip, "No affected tests: #{why}"}

      {:areas, areas} ->
        area_args = Enum.flat_map(areas, &["--only", "area:#{&1}"])
        label = "Areas #{Enum.join(areas, ", ")}: #{Enum.join(paths, ", ")}"
        {:run, label, area_args ++ exclude}
    end
  end

  def selection(paths) do
    shared = Enum.filter(paths, &full_run?/1)
    unknown = Enum.filter(paths, &(for_path(&1) == [] and executable?(&1)))

    cond do
      shared != [] -> {:full, "shared test/runtime infrastructure: #{Enum.join(shared, ", ")}"}
      unknown != [] -> {:full, "unmapped executable paths: #{Enum.join(unknown, ", ")}"}
      true -> {:areas, paths |> Enum.flat_map(&for_path/1) |> Enum.uniq() |> Enum.sort()}
    end
  end

  def module_areas(source) when is_binary(source),
    do: source |> Code.string_to_quoted!() |> module_areas()

  def module_areas(ast) do
    {_ast, modules} =
      ast
      |> Macro.prewalk([], fn
        {:defmodule, _, [name, [do: body]]} = node, acc ->
          nodes =
            case body do
              {:__block__, _, nodes} -> nodes
              node -> [node]
            end

          test? = Enum.any?(nodes, &case_use?/1)

          tags =
            for {:@, _, [{:moduletag, _, [tags]}]} <- nodes,
                is_list(tags),
                {:area, area} <- tags,
                do: area

          {node, if(test?, do: [{Macro.to_string(name), tags} | acc], else: acc)}

        node, acc ->
          {node, acc}
      end)

    modules
  end

  defp case_use?({:use, _, [{:__aliases__, _, parts} | _]}),
    do: parts |> List.last() |> Atom.to_string() |> String.ends_with?("Case")

  defp case_use?(_), do: false

  defp full_run?(path),
    do:
      path in [
        "mix.exs",
        "mix.lock",
        "Makefile",
        "Dockerfile",
        "test/test_helper.exs",
        "lib/clay.ex",
        "lib/clay/application.ex"
      ] or
        String.starts_with?(path, ["test/support/", "config/", "bin/test-", ".github/workflows/"])

  defp executable?(path),
    do:
      String.starts_with?(path, [
        "lib/",
        "test/",
        "assets/",
        "plugins/",
        "py/",
        "bin/",
        "priv/",
        "rel/",
        "deploy/"
      ])
end
