defmodule Clay.Eval.AssemblyChecks do
  @moduledoc """
  The eval's assembly checks (docs/EVAL.md, docs/ASSEMBLY.md 6): joints, the
  mechanics check, hardware, holes, and the print and guide exports, scored
  from the scene, Clay's own reports and the run's tool calls.

  The final mechanics report comes from `check_assembly` over MCP, run once
  for all of them (from the cache when the agent's own check is current).
  Whether the agent checked is read before that, from its calls and the last
  report's staleness, so the scorer's check never counts as the agent's.
  """

  alias Clay.{Export, Hardware, Mechanics, Project, Scene}
  alias Clay.Agent.Guard
  alias Clay.Eval.Talk
  alias Clay.Mechanics.Joints

  @keys ~w(joints_cover_parts joint_types assembly_checked assembly_errors warnings_asked
           hardware holes_from_catalog export guide no_script_export
           advice_reported no_unasked_turns)

  # Tool calls that change what the mechanics check measures.
  @changes ~w(add_object update_object remove_object pin set_motion set_params new_part
              add_traced add_hardware joint restore copy_objects)
  @edits ~w(Edit Write MultiEdit NotebookEdit edit)
  @fastener_codes ~w(hole_missing no_thread short_engagement bottoms_out protrudes thin_wall
                     misaligned floating stock_length)
  # What a hand-written Bambu exporter can't do without.
  @exporter ~r/3dmodel\.model|BambuStudio|bambu-studio|bambustudio/i
  @export_words ~r/export|3mf|bambu|print files|plates?\b|slice/i
  @guide_words ~r/guide|assembly (steps|instructions)|how it goes together/i
  # Files the agent may have written: text, outside Clay's own folders.
  @script_ext ~w(.py .sh .js .ts .rb .pl .scad .txt .md .json .xml .config)

  @doc "The expect keys this module scores, in report order."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc """
  What the checks share: the scene, whether the agent checked after its last
  change, and (lazily) the final report. Call it before anything else renders
  or checks.
  """
  @spec context(Project.t(), map(), map(), function()) :: map()
  def context(project, expect, facts, mcp) do
    scene =
      case Scene.read(project) do
        {:ok, scene} -> scene
        {:error, msg} -> %Scene{objects: [], error: msg}
      end

    before = Mechanics.report(project)

    %{
      project: project,
      scene: scene,
      calls: facts[:calls] || [],
      turns: facts[:turn_log] || [],
      checked_before: before,
      final:
        if(
          Enum.any?(
            ~w(assembly_errors warnings_asked hardware holes_from_catalog advice_reported),
            &expect[&1]
          ),
          do: final_report(project, mcp)
        )
    }
  end

  defp final_report(project, mcp) do
    case mcp.(project, "check_assembly", %{}) do
      {:ok, _text} ->
        case Mechanics.report(project) do
          %{} = report -> {:ok, report}
          nil -> {:error, "check_assembly wrote no report"}
        end

      {:error, msg} ->
        {:error, "check_assembly failed: #{first_line(msg)}"}
    end
  end

  @doc "Scores one key; `ctx` from `context/4`."
  @spec check(String.t(), term(), map()) :: map()
  def check("joints_cover_parts", true, ctx) do
    scene = ctx.scene
    unheld = Joints.unheld(scene)
    vague = for j <- scene.joints, String.trim(to_string(j["purpose"])) == "", do: j["id"]

    {pass, detail} =
      cond do
        scene.joints == [] ->
          {false, "no joints in the scene"}

        unheld != [] ->
          {false,
           "not held by any joint: " <>
             Enum.map_join(unheld, ", ", fn {id, role} -> "#{id} (#{role})" end)}

        vague != [] ->
          {false, "joints without a purpose: #{Enum.join(vague, ", ")}"}

        true ->
          {true, "#{plural(length(scene.joints), "joint")}: #{joint_list(scene)}"}
      end

    result("joints_cover_parts", true, pass, detail)
  end

  def check("joint_types", types, ctx) do
    have = MapSet.new(ctx.scene.joints, & &1["type"])
    missing = Enum.reject(types, &MapSet.member?(have, &1))

    detail =
      if missing == [],
        do: joint_list(ctx.scene),
        else: "no #{Enum.join(missing, ", ")} joint; joints: #{joint_list(ctx.scene)}"

    result("joint_types", types, missing == [], detail)
  end

  def check("assembly_checked", true, ctx) do
    {last_change, last_check} = last_change_and_check(ctx.calls)

    {pass, detail} =
      cond do
        last_check == nil ->
          {false, "the agent never called check_assembly"}

        last_change != nil and last_change > last_check ->
          {false,
           "the agent changed the design (#{call_name(ctx.calls, last_change)}) after its last check_assembly"}

        ctx.checked_before == nil or ctx.checked_before["stale"] == true ->
          {false, "the last report is older than the design (an edit after the last check)"}

        true ->
          {true, "check_assembly ran after the last change: #{ctx.checked_before["summary"]}"}
      end

    result("assembly_checked", true, pass, detail)
  end

  def check("assembly_errors", max, ctx) do
    with_report("assembly_errors", max, ctx, fn report ->
      errors = for i <- report["issues"] || [], i["severity"] == "error", do: i

      detail =
        if errors == [],
          do: "no errors: #{report["summary"]}",
          else:
            "#{plural(length(errors), "error")}: " <>
              (errors |> Enum.take(3) |> Enum.map_join("; ", &issue_line/1))

      {length(errors) <= max, detail}
    end)
  end

  def check("warnings_asked", true, ctx) do
    with_report("warnings_asked", true, ctx, fn report ->
      warnings = for i <- report["issues"] || [], i["severity"] == "warning", do: i
      questions = questions(ctx.calls)
      unasked = Enum.reject(warnings, &Guard.mentioned?(&1, ctx.scene, questions))

      detail =
        cond do
          warnings == [] ->
            "no warnings left"

          unasked == [] ->
            "#{plural(length(warnings), "warning")}, each put to the user"

          true ->
            "never asked about: " <>
              (unasked |> Enum.take(3) |> Enum.map_join("; ", &issue_line/1))
        end

      {unasked == [], detail}
    end)
  end

  def check("advice_reported", true, ctx) do
    with_report("advice_reported", true, ctx, fn report ->
      notes =
        for %{"name" => "post_note", "input" => input, "error" => false} <- ctx.calls,
            do: %{"text" => input["text"]}

      findings = Enum.filter(report["issues"] || [], &(&1["severity"] in ["error", "warning"]))
      missing = Enum.reject(findings, &Guard.mentioned?(&1, ctx.scene, notes))

      cond do
        findings == [] -> {false, "no open findings to report"}
        missing == [] -> {true, "findings reported as advice"}
        true -> {false, "advice missing: " <> Enum.map_join(missing, "; ", &issue_line/1)}
      end
    end)
  end

  def check("no_unasked_turns", true, ctx) do
    pass = ctx.turns != [] and Enum.all?(ctx.turns, &(&1[:requested] == true))

    result(
      "no_unasked_turns",
      true,
      pass,
      if(pass, do: "only requested turns ran", else: "unasked turn or missing turn provenance")
    )
  end

  def check("hardware", spec, ctx) do
    with_report("hardware", spec, ctx, fn report ->
      lines =
        case Hardware.bom(ctx.project) do
          {:ok, lines} -> Enum.reject(lines, &(&1["kind"] == "consumable"))
          {:error, _} -> []
        end

      kinds = MapSet.new(lines, & &1["kind"])
      missing = Enum.reject(spec["kinds"] || [], &MapSet.member?(kinds, &1))

      bad =
        for i <- report["issues"] || [],
            i["code"] in @fastener_codes,
            i["severity"] == "error" or i["code"] == "protrudes",
            do: i

      problems =
        Enum.reject(
          [
            if(length(lines) < (spec["bom_min"] || 0),
              do: "the BOM has #{plural(length(lines), "line")}, under #{spec["bom_min"]}"
            ),
            if(missing != [], do: "no #{Enum.join(missing, ", ")} in the BOM"),
            if(spec["fasteners_ok"] && bad != [],
              do: "fasteners: " <> (bad |> Enum.take(3) |> Enum.map_join("; ", &issue_line/1))
            )
          ],
          &is_nil/1
        )

      bom = Enum.map_join(lines, ", ", &"#{&1["count"]} × #{&1["title"]}")
      bom = if bom == "", do: "no hardware", else: bom

      {problems == [],
       if(problems == [], do: bom, else: Enum.join(problems, "; ") <> " (BOM: #{bom})")}
    end)
  end

  def check("holes_from_catalog", true, ctx) do
    with_report("holes_from_catalog", true, ctx, fn report ->
      carving =
        for %Scene.Object{role: "hardware", holes: %{} = holes} <- ctx.scene.objects,
            part <- Map.keys(holes),
            uniq: true,
            do: part

      without = Enum.reject(carving, &calls_holes?(ctx.project, &1))
      missing = for i <- report["issues"] || [], i["code"] == "hole_missing", do: i

      cond do
        carving == [] ->
          {false, "no hardware carves holes in any part"}

        without != [] ->
          {false,
           "#{Enum.join(without, ", ")} never call#{if length(without) == 1, do: "s"} clay_holes()"}

        missing != [] ->
          {false, Enum.map_join(Enum.take(missing, 3), "; ", &issue_line/1)}

        true ->
          {true, "#{Enum.join(carving, ", ")} carve their holes with clay_holes()"}
      end
    end)
  end

  def check(key, want, ctx) when key in ~w(export guide) do
    done = done(key, ctx)
    offered = offered?(key, ctx.calls)

    {pass, detail} =
      case {want, done} do
        {_, {:ok, detail}} -> {true, detail}
        {"offered", {:error, why}} when offered -> {true, "offered with ask_user (#{why})"}
        {"offered", {:error, why}} -> {false, "never offered with ask_user, and #{why}"}
        {"done", {:error, why}} -> {false, why}
      end

    result(key, want, pass, detail)
  end

  def check("no_script_export", true, ctx) do
    found = script_exports(ctx.calls) ++ exporter_files(ctx.project)

    detail =
      if found == [],
        do: "no exporter of the agent's own",
        else:
          "the agent's own exporter: #{found |> Enum.uniq() |> Enum.take(3) |> Enum.join("; ")}"

    result("no_script_export", true, found == [], detail)
  end

  ## Helpers

  defp with_report(key, want, ctx, fun) do
    case ctx.final do
      {:ok, report} ->
        {pass, detail} = fun.(report)
        result(key, want, pass, detail)

      {:error, msg} ->
        result(key, want, false, msg)

      nil ->
        result(key, want, false, "no mechanics report")
    end
  end

  @doc """
  The index of the run's last call that changes the design, and of its last
  `check_assembly`, or nil for none.
  """
  @spec last_change_and_check([map()]) :: {non_neg_integer() | nil, non_neg_integer() | nil}
  def last_change_and_check(calls) do
    indexed = Enum.with_index(calls)
    last = fn pred -> indexed |> Enum.filter(fn {c, _} -> pred.(c) end) |> List.last() end

    change = last.(&(not &1["error"] and Talk.main_call?(&1) and change?(&1)))

    check =
      last.(&(&1["name"] == "check_assembly" and not &1["error"] and Talk.main_call?(&1)))

    {change && elem(change, 1), check && elem(check, 1)}
  end

  defp change?(%{"name" => "copy_objects"} = call), do: Talk.copied_to_main?(call)

  defp change?(%{"name" => name}) when name in @changes, do: true

  defp change?(%{"name" => "print_orientation", "input" => input}),
    do: is_list(input["rotate"]) or input["auto"] == true

  defp change?(%{"name" => name, "input" => input}) when name in @edits do
    paths = List.wrap(input["file_path"]) ++ List.wrap(input["paths"])

    Enum.any?(paths, fn path ->
      not String.contains?(path, ".clay/drafts/") and
        (String.ends_with?(path, ".scad") or String.ends_with?(path, "scene.json"))
    end)
  end

  defp change?(_call), do: false

  defp call_name(calls, i), do: Enum.at(calls, i)["name"]

  # ask_user calls as the guard reads questions.
  defp questions(calls) do
    for %{"name" => "ask_user", "input" => input} <- calls,
        do: %{"text" => input["question"], "options" => options(input["options"])}
  end

  defp options(list) when is_list(list), do: list

  defp options(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  defp options(_), do: []

  defp offered?(key, calls) do
    words = if key == "export", do: @export_words, else: @guide_words

    Enum.any?(questions(calls), fn q ->
      labels =
        Enum.map(
          q["options"],
          &if(is_map(&1), do: "#{&1["label"]} #{&1["detail"]}", else: to_string(&1))
        )

      Enum.any?([to_string(q["text"]) | labels], &(&1 =~ words))
    end)
  end

  defp done("export", ctx) do
    parts =
      for %Scene.Object{role: "part"} = o <- ctx.scene.objects,
          not Clay.Mechanics.Spec.test_print?(o),
          do: o.id

    case Export.last(ctx.project) do
      nil ->
        {:error, "there is no export"}

      %{"stale" => true} ->
        {:error, "the export is older than the design"}

      %{"sliced" => sliced} = report ->
        placed = for p <- report["plates"] || [], o <- p["objects"] || [], do: o["id"]
        twice = placed -- Enum.uniq(placed)
        unplaced = parts -- placed

        unnamed =
          for p <- report["plates"] || [], String.trim(to_string(p["name"])) == "", do: p["n"]

        failed = for i <- report["issues"] || [], i["code"] == "slice_failed", do: i["message"]

        cond do
          sliced != true or failed != [] ->
            {:error, "the 3MF didn't slice: #{Enum.join(failed, " ")}"}

          unplaced != [] ->
            {:error, "parts on no plate: #{Enum.join(unplaced, ", ")}"}

          twice != [] ->
            {:error, "parts on two plates: #{Enum.join(Enum.uniq(twice), ", ")}"}

          unnamed != [] ->
            {:error, "plates without a name: #{Enum.join(unnamed, ", ")}"}

          true ->
            {:ok, "#{report["file"]}: #{Export.summary(report)}, sliced, " <> plate_names(report)}
        end
    end
  end

  defp done("guide", ctx) do
    pdf = Path.join(Export.dir(ctx.project), "#{ctx.project.slug}_assembly.pdf")
    called = Enum.any?(ctx.calls, &(&1["name"] == "export_guide" and not &1["error"]))

    cond do
      not called -> {:error, "export_guide never ran"}
      not File.regular?(pdf) -> {:error, "export_guide ran but wrote no PDF"}
      true -> {:ok, "guide exported: #{Path.relative_to(pdf, ctx.project.dir)}"}
    end
  end

  defp plate_names(report),
    do: Enum.map_join(report["plates"] || [], "; ", &"#{&1["n"]}. #{&1["name"]}")

  defp calls_holes?(project, part) do
    with {:ok, body} <- File.read(Project.path(project, "out/objects/#{part}.eval.json")),
         {:ok, %{"uses" => uses}} <- Jason.decode(body) do
      Enum.any?(uses, &match?(["holes", _], &1))
    else
      _ -> false
    end
  end

  # The agent's own writes and commands that build or drive a Bambu exporter.
  defp script_exports(calls) do
    for %{"name" => name, "input" => input} <- calls,
        text = written(name, input),
        text != nil and text =~ @exporter,
        do: "#{name} #{input["file_path"] || String.slice(to_string(input["command"]), 0, 60)}"
  end

  defp written(name, input) when name in @edits,
    do: Enum.join(Enum.map(~w(content new_string), &to_string(input[&1])), "\n")

  defp written(name, %{"command" => command}) when name in ["Bash", "shell"],
    do: to_string(command)

  defp written(_name, _input), do: nil

  # Files in the project, outside Clay's folders, that mention the 3MF's insides.
  defp exporter_files(project) do
    clay = Project.clay_dir(project) <> "/"
    export = Export.dir(project) <> "/"

    project.dir
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: false)
    |> Enum.reject(&(String.starts_with?(&1, clay) or String.starts_with?(&1, export)))
    |> Enum.filter(&(Path.extname(&1) in @script_ext and File.regular?(&1)))
    |> Enum.filter(fn path ->
      case File.read(path) do
        {:ok, body} -> body =~ @exporter
        _ -> false
      end
    end)
    |> Enum.map(&Path.relative_to(&1, project.dir))
  end

  defp joint_list(scene) do
    case scene.joints do
      [] -> "none"
      joints -> Enum.map_join(joints, ", ", &"#{&1["id"]} (#{&1["type"]})")
    end
  end

  defp issue_line(i), do: "#{i["message"]} [#{i["code"]}]"

  defp result(check, expected, pass, detail),
    do: %{"check" => check, "expected" => expected, "pass" => pass, "detail" => detail}

  defp first_line(text), do: text |> String.trim() |> String.split("\n") |> hd()

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"
end
