defmodule Clay.Eval.Report do
  @moduledoc """
  An eval's results (docs/EVAL.md), written to `eval/results/<time>/`:
  `report.md`, a table of every run with pass/fail and its scores, then each
  run's checks; `report.json`, the same data; `sheet.png`, a contact sheet of
  every run's final look.
  """

  alias Clay.Agent.Usage

  @cell 400
  @sheet """
  import json, sys
  from PIL import Image, ImageDraw, ImageFont

  spec = json.load(open(sys.argv[1]))
  cells, size, bar = spec["cells"], spec["cell"], 66
  cols = spec.get("cols") or min(4, len(cells))
  rows = -(-len(cells) // cols)
  sheet = Image.new("RGB", (cols * size, rows * (size + bar)), "white")
  draw = ImageDraw.Draw(sheet)
  font = ImageFont.load_default(size=16)
  for i, cell in enumerate(cells):
      x, y = i % cols * size, i // cols * (size + bar)
      if cell["image"]:
          img = Image.open(cell["image"]).convert("RGB")
          img.thumbnail((size, size))
          sheet.paste(img, (x + (size - img.width) // 2, y + (size - img.height) // 2))
      else:
          draw.text((x + size // 2, y + size // 2), "no look", fill="#9ca3af", font=font, anchor="mm")
      draw.rectangle([x, y + size, x + size - 1, y + size + bar - 1], fill="#15803d" if cell["passed"] else "#b91c1c")
      draw.multiline_text((x + 12, y + size + 10), cell["label"], fill="white", font=font, spacing=4)
  sheet.save(spec["out"])
  """

  @doc """
  Writes report.md, report.json and sheet.png into `dir` and returns the
  summary to print: the headline and the table of runs.
  """
  @spec write(Path.t(), map(), [map()]) :: String.t()
  def write(dir, meta, runs) do
    File.mkdir_p!(dir)

    json =
      Map.merge(meta, %{
        "passed" => count(runs, true),
        "failed" => count(runs, false),
        "runs" => runs,
        "comparison" => comparison(meta, runs)
      })

    File.write!(Path.join(dir, "report.json"), Jason.encode_to_iodata!(json, pretty: true))

    sheet = sheet(dir, meta, runs)
    summary = summary(meta, runs)

    details = Enum.map_join(runs, "\n", &details/1)
    sheet_line = if sheet, do: "![Every run's final look](sheet.png)\n\n", else: ""
    File.write!(Path.join(dir, "report.md"), "#{summary}\n#{sheet_line}#{details}")

    summary
  end

  defp count(runs, passed), do: Enum.count(runs, &(&1["passed"] == passed))

  ## Markdown

  defp summary(meta, runs) do
    """
    # Clay eval #{meta["stamp"]}

    #{meta["backend"]} · #{plural(length(runs), "run")} · #{count(runs, true)} passed, #{count(runs, false)} failed · #{meta["minutes"]} min

    #{lineup_table(comparison(meta, runs))}
    | scenario | run | result | failed checks | turns | minutes | tool calls | tool errors | longest reply | questions | estimated API cost |
    |---|---|---|---|---|---|---|---|---|---|---|
    #{Enum.map_join(runs, "\n", &row/1)}
    """
  end

  defp comparison(%{"lineup" => [_ | _] = entries}, runs) do
    columns = Enum.map(entries, & &1["id"])

    rows =
      runs
      |> Enum.group_by(& &1["scenario"])
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {scenario, results} ->
        %{
          "scenario" => scenario,
          "picked" => get_in(hd(results), ["metadata", "picked"]),
          "cells" => lineup_cells(columns, results)
        }
      end)

    %{"columns" => columns, "rows" => rows, "totals" => lineup_cells(columns, runs)}
  end

  defp comparison(_meta, _runs), do: nil

  defp lineup_cells(columns, runs) do
    Map.new(columns, fn entry ->
      results = Enum.filter(runs, &(&1["lineup_entry"] == entry))
      costs = Enum.map(results, & &1["estimated_cost_usd"])
      usages = Enum.map(results, & &1["usage"])
      minutes = Enum.map(results, & &1["minutes"])

      {entry,
       %{
         "passed" => results != [] and Enum.all?(results, & &1["passed"]),
         "passes" => count(results, true),
         "runs" => length(results),
         "minutes" =>
           if(Enum.all?(minutes, &is_number/1), do: Float.round(Enum.sum(minutes) * 1.0, 2)),
         "estimated_cost_usd" =>
           if(costs != [] and Enum.all?(costs, &is_number/1), do: Enum.sum(costs)),
         "usage" => if(usages != [] and Enum.all?(usages, &is_map/1), do: Usage.sum(usages)),
         "tool_calls" =>
           if(Enum.all?(results, &is_map(&1["tool_calls"])),
             do: Enum.sum(for run <- results, {_name, n} <- run["tool_calls"], do: n)
           )
       }}
    end)
  end

  defp lineup_table(nil), do: ""

  defp lineup_table(comparison) do
    columns = comparison["columns"]
    header = "| scenario | " <> Enum.map_join(columns, " | ", &cell/1) <> " |"
    divider = "|---|" <> Enum.map_join(columns, "", fn _ -> "---|" end)

    rows =
      Enum.map(comparison["rows"], fn row ->
        scenario = row["scenario"] <> picked(row["picked"])

        "| #{cell(scenario)} | " <>
          Enum.map_join(columns, " | ", &lineup_cell(row["cells"][&1])) <> " |"
      end)

    total =
      "| **Total** | " <>
        Enum.map_join(columns, " | ", &lineup_cell(comparison["totals"][&1])) <> " |"

    Enum.join([header, divider] ++ rows ++ [total], "\n") <> "\n"
  end

  defp lineup_cell(metrics) do
    spend =
      if is_number(metrics["estimated_cost_usd"]) do
        Usage.format_cost(metrics["estimated_cost_usd"])
      else
        case metrics["usage"] do
          %{} = counts ->
            values = Map.values(counts)

            if Enum.all?(values, &is_number/1),
              do: "#{Enum.sum(values)} tokens",
              else: "usage unavailable"

          _ ->
            "usage unavailable"
        end
      end

    time =
      if is_number(metrics["minutes"]), do: "#{metrics["minutes"]} min", else: "time unavailable"

    calls =
      if is_number(metrics["tool_calls"]),
        do: "#{metrics["tool_calls"]} calls",
        else: "calls unavailable"

    "#{if metrics["passed"], do: "pass", else: "**FAIL**"} (#{metrics["passes"]}/#{metrics["runs"]}) · #{time} · #{spend} · #{calls}"
  end

  defp picked(%{"entry" => entry}) when is_binary(entry), do: "; you picked #{entry}"
  defp picked(_), do: ""

  defp row(run) do
    failed =
      if run["error"],
        do: "error",
        else: run["checks"] |> Enum.reject(& &1["pass"]) |> Enum.map_join(", ", & &1["check"])

    questions = run["questions"] || []
    pictures = if Enum.any?(questions, & &1["pictures"]), do: ", with pictures", else: ""

    cells = [
      if(run["lineup_entry"],
        do: "#{run["scenario"]} · #{run["lineup_entry"]}",
        else: run["scenario"]
      ),
      run["run"],
      if(run["passed"], do: "pass", else: "**FAIL**"),
      failed,
      run["turns"],
      run["minutes"],
      run |> Map.get("tool_calls", %{}) |> Map.values() |> Enum.sum(),
      run |> Map.get("tool_errors", %{}) |> Map.values() |> Enum.sum(),
      get_in(run, ["reply_words", "longest"]),
      "#{length(questions)}#{pictures}",
      Usage.format_cost(run["estimated_cost_usd"])
    ]

    "| " <> Enum.map_join(cells, " | ", &cell/1) <> " |"
  end

  defp details(run) do
    """
    ## #{run["scenario"]} ##{run["run"]}: #{if run["passed"], do: "pass", else: "FAIL"}

    #{run["title"]}. Project `#{run["slug"]}`#{if run["kept"], do: ", kept at `#{run["kept"]}`", else: ", deleted"}.
    #{if run["lineup_entry"], do: "Lineup: #{cell(run["lineup_entry"])}."}#{picked(get_in(run, ["metadata", "picked"]))}
    #{error(run)}#{checks(run["checks"])}#{facts(run)}#{turn_usage(run)}
    """
  end

  defp error(%{"error" => error}) when is_binary(error), do: "\n```\n#{String.trim(error)}\n```\n"
  defp error(_run), do: ""

  defp checks([]), do: ""

  defp checks(checks) do
    rows =
      Enum.map_join(checks, "\n", fn c ->
        "| #{c["check"]} | #{cell(expected(c["expected"]))} | #{if c["pass"], do: "pass", else: "**FAIL**"} | #{cell(c["detail"])} |"
      end)

    "\n| check | expected | result | detail |\n|---|---|---|---|\n#{rows}\n"
  end

  defp expected(value) when is_binary(value), do: value
  defp expected(value), do: Jason.encode!(value)

  defp facts(%{"turns" => turns} = run) when is_integer(turns) do
    [
      "Stopped: #{run["stopped"]}. #{plural(turns, "turn")}, agent seconds #{Enum.join(run["turn_seconds"], ", ")}.",
      usage(run),
      "Tool calls: #{tally(run["tool_calls"])}. Errors: #{tally(run["tool_errors"])}.",
      "Replies: #{length(run["replies"])}, longest #{run["reply_words"]["longest"]} words, mean #{run["reply_words"]["mean"]}.",
      questions(run["questions"])
      | Enum.map(run["guard"] || [], &"Turn guard sent: #{&1}") ++
          Enum.map(run["notes"], &"Note: #{&1}")
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.map_join("", &"\n- #{&1}")
  end

  defp facts(_run), do: ""

  defp usage(%{"usage" => %{} = counts} = run) do
    Usage.text(Map.put(counts, "estimated_cost_usd", run["estimated_cost_usd"]))
  end

  defp usage(_run), do: "Token usage unavailable. Estimated API cost unavailable."

  defp turn_usage(%{"turn_usage" => [_ | _] = usages}) do
    rows =
      usages
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {usage, n} ->
        usage = usage || %{}

        values = [
          n,
          usage["ordinary_input"],
          usage["cache_write"],
          usage["cache_read"],
          usage["output"],
          Usage.format_cost(usage["estimated_cost_usd"]),
          usage["pricing_basis"]
        ]

        "| " <> Enum.map_join(values, " | ", &cell/1) <> " |"
      end)

    "\n\n| CLI turn | ordinary input | cache write | cache read | output | estimated API cost | pricing basis |\n" <>
      "|---|---|---|---|---|---|---|\n#{rows}\n"
  end

  defp turn_usage(_run), do: ""

  defp tally(counts) when map_size(counts) == 0, do: "none"

  defp tally(counts) do
    counts
    |> Enum.sort_by(fn {name, n} -> {-n, name} end)
    |> Enum.map_join(", ", fn {name, n} -> "#{name} #{n}" end)
  end

  defp questions([]), do: "Questions: none."

  defp questions(questions) do
    listed =
      Enum.map_join(questions, "", fn q ->
        pictures = if q["pictures"], do: " (pictures)", else: ""

        answer =
          if q["answer"],
            do: " → #{inspect(q["answer"])} (#{q["rule"]})",
            else: " → not answered"

        "\n  - #{q["text"]} [#{Enum.join(q["options"], " / ")}]#{pictures}#{answer}"
      end)

    "Questions:" <> listed
  end

  defp cell(nil), do: ""

  defp cell(value),
    do: value |> to_string() |> String.replace("|", "\\|") |> String.replace("\n", " ")

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  ## Contact sheet

  defp sheet(dir, meta, runs) do
    runs = if meta["lineup"], do: Enum.sort_by(runs, &{&1["scenario"], &1["run"]}), else: runs

    cells =
      for run <- runs do
        %{
          image: run["look"] && Path.join(dir, run["look"]),
          label:
            "#{run["scenario"]} ##{run["run"]} · #{if run["passed"], do: "pass", else: "FAIL"}\n#{sheet_label(meta, run)}",
          passed: run["passed"]
        }
      end

    spec = Path.join(dir, "sheet.json")
    out = Path.join(dir, "sheet.png")

    File.write!(
      spec,
      Jason.encode!(%{
        cells: cells,
        cell: @cell,
        out: out,
        cols: meta["lineup"] && length(meta["lineup"])
      })
    )

    uv = System.find_executable("uv") || Path.expand("~/.local/bin/uv")
    py = Application.fetch_env!(:clay, :py_project)

    {_out, status} =
      Clay.Process.cmd(uv, ["run", "--quiet", "--project", py, "python", "-c", @sheet, spec],
        stderr_to_stdout: true
      )

    File.rm(spec)
    status == 0
  end

  defp sheet_label(meta, run) do
    case Enum.find(meta["lineup"] || [], &(&1["id"] == run["lineup_entry"])) do
      nil ->
        ""

      entry ->
        Clay.Agent.Catalog.label(
          entry["backend"],
          entry["settings"]["model"],
          entry["settings"]["effort"]
        )
    end
  end
end
