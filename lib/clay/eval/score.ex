defmodule Clay.Eval.Score do
  @moduledoc """
  Scores a finished run against its scenario's `expect` (docs/EVAL.md) with
  Clay's own checks, never the agent's word: the MCP tools (`look`, `scene`,
  `check_fit`, `printability`), the project's files (the scene, the traces,
  the last render's manifest, each part's STL), clay-py's printability and
  the eval's own geometry (`Clay.Eval.Geometry`), and what the run's stream
  showed of the conversation (`Clay.Eval.Talk`).
  """

  alias Clay.{Assembly, Chat, Cli, Project, Scene}
  alias Clay.Workpad.Drafts
  alias Clay.Eval.{AssemblyChecks, ComplianceChecks, Geometry, Mesh, PluginChecks, Talk}

  @order ~w(parts fixtures_include fixture_params fit held supported watertight thin_walls
            printable uses_negative hung_on trace_truth) ++
           AssemblyChecks.keys() ++
           ComplianceChecks.keys() ++
           PluginChecks.keys() ++
           ~w(drafts_opened main_untouched_until_copy copy_only_named copies_into_main
              drafts_left_max draft_pictures_min
              tweak_through_draft main_refusals_max tool_calls_max uncopied_max
              tools_used notes_posted notes_on_tweaks_max sheet_before_model sheets_on_tweaks_max
              reply_words_max reply_sentences_max prose_questions_max
              progress_notes_max tool_errors_max outside_project_max hidden_cuts_max max_minutes)
  @as_modelled [0, 0, 0]
  @axis_rotations [[0, 0, 0], [180, 0, 0], [90, 0, 0], [-90, 0, 0], [0, 90, 0], [0, -90, 0]]

  # A fixture sits in a pocket when most of its volume is inside the part's hull.
  @inside 0.5
  # A part hangs on context it touches: check_fit's closest distance at rest.
  @touching_mm 0.5
  @max_gap_mm 2
  @min_wall_mm 1.2
  @max_thin_mm2 5
  @max_play_mm 5
  # pocket_fit samples a 0.1 mm grid, so a tool that just fits can read a few
  # hundredths out.
  @fit_slop_mm 0.05
  # A traced fixture thinner than its tool makes a pocket too shallow for it.
  @thickness_slop_mm 1

  @type mcp :: (Project.t(), String.t(), map() -> {:ok, String.t()} | {:error, String.t()})
  @type check :: %{String.t() => term()}

  @doc """
  `facts` has the run's `calls` (`"name"`, `"input"`, `"error"` and `"result"`
  of every tool call), `replies`, `turn_log` (`Clay.Eval.Talk` turns),
  `baseline` (main's fingerprint after setup), `minutes`, and `truth`, the
  synthetic mat photo's tools or nil. Returns the
  checks, in the contract's order, the final look (an absolute path, or nil)
  and the `scene` tool's answer.
  """
  @spec run(Project.t(), map(), map(), mcp()) :: %{
          checks: [check()],
          look: Path.t() | nil,
          scene: String.t()
        }
  def run(%Project{} = project, expect, facts, mcp) do
    # Whether the agent checked its assembly is read before anything here renders.
    assembly =
      if Enum.any?(AssemblyChecks.keys(), &expect[&1]),
        do: AssemblyChecks.context(project, expect, facts, mcp)

    # The look renders whatever the agent left unrendered, so the files below are current.
    look = final_look(project, mcp)
    {_, scene_text} = mcp.(project, "scene", %{})

    plugins =
      if Enum.any?(PluginChecks.keys(), &expect[&1]), do: PluginChecks.context(project, facts)

    compliance =
      if Enum.any?(ComplianceChecks.keys(), &expect[&1]),
        do: ComplianceChecks.context(project, expect, facts, mcp)

    ctx =
      project
      |> context(expect, facts, mcp)
      |> Map.merge(%{assembly: assembly, plugins: plugins, compliance: compliance})

    # An expectation that's absent or false (watertight: false) isn't checked.
    checks = for key <- @order, value = expect[key], do: check(key, value, ctx)

    %{checks: checks, look: look, scene: scene_text}
  end

  @doc "Generic checks for a proposal, without a scenario or an agent's self score."
  def proposal(%Project{} = project, mcp) do
    expect = %{
      "parts" => %{"min" => 1},
      "watertight" => true,
      "printable" => %{"max_islands" => 1, "try_rotations" => true},
      "fit" => "ok",
      "assembly_errors" => 0
    }

    parts = Enum.filter(Scene.load(project).objects, &(&1.role == "part"))

    expect =
      if Enum.all?(parts, &Clay.Laser.part?/1), do: Map.delete(expect, "printable"), else: expect

    calls =
      for part <- parts,
          rotate = part.print["rotate"],
          do: %{"name" => "printability", "input" => %{"id" => part.id, "rotate" => rotate}}

    result = run(project, expect, %{calls: calls, replies: []}, mcp)
    checks = result.checks
    rendered = Enum.find(checks, &(&1["check"] == "parts"))

    %{
      "render_ok" => rendered && rendered["pass"],
      "checks" => %{
        "pass" => Enum.count(checks, &(&1["pass"] == true)),
        "warn" => Enum.count(checks, &is_nil(&1["pass"])),
        "fail" => Enum.count(checks, &(&1["pass"] == false)),
        "items" => checks
      }
    }
  end

  defp final_look(project, mcp) do
    with {:ok, text} <- mcp.(project, "look", %{"views" => ["iso"]}),
         [_, rel] <- Regex.run(~r/Saved: (\S+\.png)/, text) do
      Path.join(project.dir, rel)
    else
      _ -> nil
    end
  end

  defp context(project, expect, facts, mcp) do
    scene =
      case Scene.read(project) do
        {:ok, scene} -> scene
        {:error, msg} -> %Scene{objects: [], error: msg}
      end

    manifest = Assembly.manifest(project) || %{}
    fixtures = for o <- scene.objects, o.role == "fixture", do: o

    since =
      case Talk.last_message(facts[:turn_log] || []) do
        [%{at: at} | _] -> at
        _ -> nil
      end

    %{
      project: project,
      facts: facts,
      copies: copies(project),
      uncopied:
        if(expect["parts"] || expect["uncopied_max"],
          do: Drafts.uncopied(project, since),
          else: []
        ),
      mcp: mcp,
      scene: scene,
      manifest: manifest,
      rendered: Map.new(manifest["objects"] || [], &{&1["id"], &1}),
      parts: for(o <- scene.objects, o.role == "part", do: o),
      fixtures: fixtures,
      traced: traced(project, fixtures),
      # One fit check serves every check that reads it.
      fit: if(Enum.any?(~w(fit supported hung_on), &expect[&1]), do: fit(project, mcp))
    }
  end

  ## Checks

  defp check("drafts_opened", range, ctx) do
    count = Talk.drafts_opened(ctx.facts.calls)
    result("drafts_opened", range, in_range?(count, range), "#{count} drafts opened")
  end

  defp check("main_untouched_until_copy", true, ctx) do
    pass = Talk.main_untouched?(turn_log(ctx), ctx.facts[:baseline], ctx.copies)

    result(
      "main_untouched_until_copy",
      true,
      pass,
      if(pass,
        do: "main stayed at its setup fingerprint until copying",
        else: "main changed before its first copy, or the baseline is missing"
      )
    )
  end

  defp check("copy_only_named", true, ctx) do
    changed = Talk.unexpected_copy_changes(ctx.copies)

    result(
      "copy_only_named",
      true,
      changed == [],
      if(changed == [],
        do: "every copy changed only its named objects, family and removals",
        else: "also changed: #{Enum.join(changed, ", ")}"
      )
    )
  end

  defp check("copies_into_main", range, ctx) do
    count = length(ctx.copies)
    result("copies_into_main", range, in_range?(count, range), "#{count} copies into main")
  end

  defp check("drafts_left_max", max, ctx) do
    count = length(Drafts.list(ctx.project))
    result("drafts_left_max", max, count <= max, "#{count} open drafts left")
  end

  defp check("draft_pictures_min", min, ctx) do
    ids = ctx.project |> Chat.history(1_000_000) |> Talk.pictured_drafts()

    result(
      "draft_pictures_min",
      min,
      length(ids) >= min,
      "#{length(ids)} drafts with pictures: #{Enum.join(ids, ", ")}"
    )
  end

  defp check("tweak_through_draft", true, ctx) do
    pass = Talk.tweak_through_draft?(turn_log(ctx), ctx.facts[:baseline])

    result(
      "tweak_through_draft",
      true,
      pass,
      if(pass,
        do: "the last scripted message changed main through a copy",
        else:
          "the last scripted message needs both a changed fingerprint and a successful copy into main"
      )
    )
  end

  defp check("main_refusals_max", max, ctx) do
    calls = Talk.main_refusals(ctx.facts.calls)
    names = Enum.map_join(calls, ", ", & &1["name"])

    result(
      "main_refusals_max",
      max,
      length(calls) <= max,
      "#{length(calls)} refused design calls on main: #{names}"
    )
  end

  defp check("tool_calls_max", max, ctx) do
    count = length(ctx.facts.calls)
    result("tool_calls_max", max, count <= max, "#{count} tool calls")
  end

  defp check("uncopied_max", max, ctx) do
    result(
      "uncopied_max",
      max,
      length(ctx.uncopied) <= max,
      if(ctx.uncopied == [],
        do: "no work left only in drafts",
        else: "only in drafts: #{uncopied_names(ctx.uncopied)}"
      )
    )
  end

  defp check(key, value, ctx) when key in unquote(AssemblyChecks.keys()),
    do: AssemblyChecks.check(key, value, ctx.assembly)

  defp check(key, value, ctx) when key in unquote(ComplianceChecks.keys()),
    do: ComplianceChecks.check(key, value, ctx.compliance)

  defp check(key, value, ctx) when key in unquote(PluginChecks.keys()),
    do: PluginChecks.check(key, value, ctx.plugins)

  defp check("parts", %{"min" => min} = expect, ctx) do
    {ok, broken} = Enum.split_with(ctx.parts, &(render_problem(ctx, &1.id) == nil))
    broken = Enum.map(broken, &render_problem(ctx, &1.id))

    detail =
      Enum.join(
        [plural(length(ok), "printed part") <> names(ok) | broken] ++
          scene_error(ctx) ++
          if(ctx.uncopied == [],
            do: [],
            else: ["only in drafts: #{uncopied_names(ctx.uncopied)}"]
          ),
        "; "
      )

    result("parts", expect, length(ok) >= min, detail)
  end

  defp check("fixtures_include", names, ctx) do
    missing =
      for {name, n} <- Enum.frequencies(names),
          length(named(ctx, name)) < n,
          do: name

    all = Enum.map_join(ctx.fixtures, ", ", & &1.id)

    detail =
      if missing == [],
        do: "fixtures: #{all}",
        else: "missing #{Enum.join(missing, ", ")}; fixtures: #{all}"

    result("fixtures_include", names, missing == [], detail)
  end

  defp check("fixture_params", wanted, ctx) do
    library = library_defaults()

    rows =
      for {name, params} <- wanted do
        case named(ctx, name) do
          [] ->
            {false, "no fixture #{name}"}

          objects ->
            misses =
              for o <- objects,
                  {param, want} <- params,
                  got = param_value(o, param, library),
                  not matches?(got, want),
                  do: "#{o.id} #{param} = #{show(got)}, not #{show_want(want)}"

            if misses == [],
              do: {true, "#{Enum.map_join(objects, ", ", & &1.id)}: #{show_params(params)}"},
              else: {false, Enum.join(misses, "; ")}
        end
      end

    result(
      "fixture_params",
      wanted,
      Enum.all?(rows, &elem(&1, 0)),
      Enum.map_join(rows, "; ", &elem(&1, 1))
    )
  end

  defp check("fit", "ok", ctx) do
    case ctx.fit do
      {:ok, text, pairs} ->
        bad =
          for p <- pairs, p.status != "ok", do: "#{p.other} vs #{p.part}: #{p.status}#{p.rest}"

        cond do
          bad != [] -> result("fit", "ok", false, Enum.join(bad, "; "))
          pairs != [] -> result("fit", "ok", true, "#{plural(length(pairs), "pair")}, all ok")
          text =~ ~r/nothing to check/i -> result("fit", "ok", true, first_line(text))
          true -> result("fit", "ok", false, "can't read check_fit's answer: #{first_line(text)}")
        end

      {:error, msg} ->
        result("fit", "ok", false, msg)
    end
  end

  defp check("held", spec, ctx) do
    opts = if is_map(spec), do: spec, else: %{}
    max_proud = opts["max_proud_mm"] || 0
    except = opts["except"] || []
    held = for o <- ctx.fixtures, not Enum.any?(except, &named?(ctx, o, &1)), do: o.id

    # The parts that carve each held fixture, from the last render.
    pairs =
      for %{"part" => part, "fixture" => fixture} <- ctx.manifest["negatives"] || [],
          fixture in held,
          Enum.any?(ctx.parts, &(&1.id == part)),
          uniq: true,
          do: {part, fixture}

    case Geometry.held(ctx.project, ctx.manifest, pairs) do
      {:ok, rows} ->
        verdicts = for id <- held, do: held_verdict(id, rows, max_proud)

        detail =
          if held == [],
            do: "no fixture to hold#{if except != [], do: " besides #{Enum.join(except, ", ")}"}",
            else: Enum.map_join(verdicts, "; ", &elem(&1, 1))

        result("held", spec, held != [] and Enum.all?(verdicts, &elem(&1, 0)), detail)

      {:error, msg} ->
        result("held", spec, false, msg)
    end
  end

  defp check("supported", spec, ctx) do
    opts = if is_map(spec), do: spec, else: %{}
    max_gap = opts["max_gap_mm"] || @max_gap_mm
    except = opts["except"] || []
    parts = MapSet.new(ctx.parts, & &1.id)
    fixtures = for o <- ctx.fixtures, not Enum.any?(except, &named?(ctx, o, &1)), do: o.id

    case ctx.fit do
      {:ok, _text, pairs} ->
        rows =
          for id <- fixtures do
            gaps =
              for p <- pairs,
                  p.other == id and MapSet.member?(parts, p.part) and is_number(p.clearance),
                  do: {p.clearance, p.part}

            case Enum.min(gaps, fn -> nil end) do
              nil -> {false, "#{id} is checked against no part"}
              {gap, part} -> {gap <= max_gap, "#{id} #{num(gap)} mm from #{part}"}
            end
          end

        detail = if rows == [], do: "no fixtures", else: Enum.map_join(rows, "; ", &elem(&1, 1))
        result("supported", spec, rows != [] and Enum.all?(rows, &elem(&1, 0)), detail)

      {:error, msg} ->
        result("supported", spec, false, msg)
    end
  end

  defp check("watertight", true, ctx) do
    problems = for part <- ctx.parts, problem = watertight(ctx, part.id), do: problem

    detail =
      cond do
        ctx.parts == [] -> "no parts"
        problems == [] -> "#{plural(length(ctx.parts), "part")}, each one closed body"
        true -> Enum.join(problems, "; ")
      end

    result("watertight", true, ctx.parts != [] and problems == [], detail)
  end

  defp check("thin_walls", spec, ctx) do
    opts = if is_map(spec), do: spec, else: %{}
    min = opts["min_mm"] || @min_wall_mm
    max_area = opts["max_area_mm2"] || @max_thin_mm2
    rows = for part <- ctx.parts, do: {part.id, thin_walls(ctx, part.id, min)}

    pass =
      rows != [] and
        Enum.all?(rows, fn
          {_, {:ok, area, _}} -> area <= max_area
          _ -> false
        end)

    detail =
      if rows == [],
        do: "no parts",
        else:
          Enum.map_join(rows, "; ", fn
            {id, {:ok, _area, nil}} ->
              "#{id}: no wall under #{num(min)} mm"

            {id, {:ok, area, thinnest}} ->
              "#{id}: #{round(area)} mm² under #{num(min)} mm, thinnest #{num(thinnest)} mm"

            {id, {:error, msg}} ->
              "#{id}: #{msg}"
          end)

    result("thin_walls", spec, pass, detail)
  end

  defp check("printable", limits, ctx) do
    suggested = suggested(ctx)

    rows =
      for part <- ctx.parts, not Clay.Laser.part?(part) do
        tries = orientations(suggested[part.id] || [], limits["try_rotations"] == true)
        {part.id, best(ctx, part.id, tries, limits)}
      end

    detail =
      if rows == [],
        do: "no parts",
        else: Enum.map_join(rows, "; ", fn {id, row} -> "#{id}: #{row.detail}" end)

    result(
      "printable",
      limits,
      rows != [] and Enum.all?(rows, fn {_, row} -> row.pass end),
      detail
    )
  end

  defp check("uses_negative", true, ctx) do
    ids = MapSet.new(ctx.parts, & &1.id)

    carved =
      for %{"part" => part, "fixture" => fixture} <- ctx.manifest["negatives"] || [],
          MapSet.member?(ids, part),
          uniq: true,
          do: "#{part} carves #{fixture}"

    detail =
      if carved == [],
        do: "no part carves a fixture's negative (clay_negative) in the last render",
        else: Enum.join(carved, ", ")

    result("uses_negative", true, carved != [], detail)
  end

  defp check("hung_on", name, ctx) do
    targets =
      for o <- ctx.scene.objects,
          o.role == "context",
          o.id == name or library(o) == name,
          do: o.id

    hung =
      for part <- ctx.parts,
          on = Enum.find(ancestors(ctx.scene, part.id), &(&1 in targets)),
          do: {part.id, on, gap(ctx.fit, on, part.id)}

    seated = for {_part, _on, gap} = row <- hung, is_number(gap) and gap <= @touching_mm, do: row

    {pass, detail} =
      cond do
        targets == [] ->
          {false, "no context object #{name} in the scene"}

        hung == [] ->
          {false, "no part is pinned to #{Enum.join(targets, ", ")}"}

        true ->
          {seated != [],
           Enum.map_join(hung, ", ", fn
             {part, on, gap} when is_number(gap) and gap <= @touching_mm ->
               "#{part} on #{on}"

             {part, on, gap} when is_number(gap) ->
               "#{part} pinned to #{on} but #{num(gap)} mm off it"

             {part, on, _} ->
               "#{part} pinned to #{on}, which check_fit didn't measure"
           end)}
      end

    result("hung_on", name, pass, detail)
  end

  defp check("trace_truth", spec, ctx) do
    opts = if is_map(spec), do: spec, else: %{}
    max_play = opts["max_play_mm"] || @max_play_mm

    traced =
      for {_trace_id, fixture, object} <- ctx.traced,
          o = Enum.find(ctx.fixtures, &(&1.id == fixture)),
          do: %{
            fixture: fixture,
            stl: Assembly.stl_path(ctx.project, fixture),
            centroid: object["centroid"],
            clearance: o.clearance || Scene.Object.default_clearance()
          }

    tools = ctx.facts[:truth] || []

    case tools != [] && Geometry.truth(tools, Enum.uniq(traced)) do
      false ->
        result(
          "trace_truth",
          spec,
          false,
          "the run has no synthetic mat photo to measure against"
        )

      {:ok, rows} ->
        verdicts = Enum.map(rows, &truth_verdict(&1, max_play))
        detail = Enum.map_join(verdicts, "; ", &elem(&1, 1))
        result("trace_truth", spec, Enum.all?(verdicts, &elem(&1, 0)), detail)

      {:error, msg} ->
        result("trace_truth", spec, false, msg)
    end
  end

  defp check("tools_used", names, ctx) do
    called = MapSet.new(ctx.facts.calls, & &1["name"])
    missing = Enum.reject(names, &MapSet.member?(called, &1))
    detail = if missing == [], do: "all called", else: "never called #{Enum.join(missing, ", ")}"
    result("tools_used", names, missing == [], detail)
  end

  defp check("reply_words_max", max, ctx) do
    {longest, reply} =
      ctx.facts.replies |> Enum.map(&{Talk.words(&1), &1}) |> Enum.max(fn -> {0, ""} end)

    detail =
      "longest reply #{longest} words" <> if(longest > max, do: ": #{quoted(reply)}", else: "")

    result("reply_words_max", max, longest <= max, detail)
  end

  defp check("notes_posted", range, ctx) do
    groups = note_counts(ctx)
    first = groups |> Enum.max_by(fn {left, _} -> left end, fn -> {0, 0} end) |> elem(1)

    result(
      "notes_posted",
      range,
      first >= range["min"] and first <= range["max"],
      "#{first} notes on the first scripted message (#{range["min"]} to #{range["max"]})"
    )
  end

  defp check("notes_on_tweaks_max", max, ctx) do
    groups = note_counts(ctx)
    first = groups |> Map.keys() |> Enum.max(fn -> 0 end)
    most = groups |> Map.delete(first) |> Map.values() |> Enum.max(fn -> 0 end)

    result(
      "notes_on_tweaks_max",
      max,
      most <= max,
      "most notes on a later scripted message: #{most}"
    )
  end

  defp check("sheet_before_model", true, ctx) do
    calls =
      ctx
      |> scripted_calls()
      |> Enum.max_by(fn {left, _} -> left end, fn -> {0, []} end)
      |> elem(1)

    sheet = Enum.find_index(calls, &drawn_sheet?/1)
    model = Enum.find_index(calls, &Talk.model_call?(&1, ctx.project.dir))

    first_item =
      Enum.find_index(calls, fn call ->
        drawn_sheet?(call) or
          (call["has_image"] == true and call["error"] == false and
             Clay.Workpad.records?(call["name"])) or
          Talk.posted_notes([call]) != []
      end)

    result(
      "sheet_before_model",
      true,
      sheet != nil and model != nil and sheet < model and sheet == first_item,
      "first scripted message: draw_sheet #{call_position(sheet)}, first model #{call_position(model)}, first drafting item #{call_position(first_item)}"
    )
  end

  defp check("sheets_on_tweaks_max", max, ctx) do
    groups = scripted_calls(ctx)
    first = groups |> Map.keys() |> Enum.max(fn -> 0 end)

    most =
      groups
      |> Map.delete(first)
      |> Map.values()
      |> Enum.map(&Enum.count(&1, fn call -> drawn_sheet?(call) end))
      |> Enum.max(fn -> 0 end)

    result(
      "sheets_on_tweaks_max",
      max,
      most <= max,
      "most sheets on a later scripted message: #{most}"
    )
  end

  defp check("reply_sentences_max", max, ctx) do
    {most, reply} =
      ctx.facts.replies |> Enum.map(&{Talk.sentences(&1), &1}) |> Enum.max(fn -> {0, ""} end)

    detail =
      "most sentences in a reply: #{most}" <> if(most > max, do: ", #{quoted(reply)}", else: "")

    result("reply_sentences_max", max, most <= max, detail)
  end

  defp check("prose_questions_max", max, ctx) do
    asked = Talk.prose_questions(turn_log(ctx))

    count(
      "prose_questions_max",
      max,
      asked,
      "no turn ended on a question outside ask_user",
      &"#{plural(&1, "turn")} ended on a question outside ask_user",
      &quoted(last_sentence(&1))
    )
  end

  defp check("progress_notes_max", max, ctx) do
    notes = Talk.notes(turn_log(ctx))

    count(
      "progress_notes_max",
      max,
      notes,
      "no progress notes",
      &plural(&1, "progress note"),
      &quoted/1
    )
  end

  defp check("tool_errors_max", max, ctx) do
    failed = Talk.errors(ctx.facts.calls)

    count("tool_errors_max", max, failed, "no tool errors", &plural(&1, "tool error"), fn call ->
      "#{call["name"]} #{quoted(call_summary(call))}#{if call["result"], do: " → " <> quoted(call["result"]), else: ""}"
    end)
  end

  defp check("outside_project_max", max, ctx) do
    outside = Talk.outside(ctx.facts.calls, ctx.project.dir)

    count(
      "outside_project_max",
      max,
      outside,
      "every file and shell call stayed in the project",
      &"#{plural(&1, "path")} outside the project",
      fn {tool, path} -> "#{tool} #{path}" end
    )
  end

  defp check("hidden_cuts_max", max, ctx) do
    hidden = Talk.hidden_cuts(ctx.facts.calls)

    count(
      "hidden_cuts_max",
      max,
      hidden,
      "every section look faced its cut",
      &"#{plural(&1, "section view")} faced the kept side, hiding the cut",
      & &1
    )
  end

  defp check("max_minutes", max, ctx) do
    minutes = ctx.facts.minutes
    result("max_minutes", max, minutes <= max, "#{Float.round(minutes * 1.0, 1)} min")
  end

  defp result(check, expected, pass, detail),
    do: %{"check" => check, "expected" => expected, "pass" => pass, "detail" => detail}

  # A count of things the conversation should have none (or few) of.
  defp count(check, max, found, none, headline, show) do
    n = length(found)

    detail =
      if n == 0,
        do: none,
        else: "#{headline.(n)}: #{found |> Enum.take(3) |> Enum.map_join("; ", show)}"

    result(check, max, n <= max, detail)
  end

  defp turn_log(ctx), do: ctx.facts[:turn_log] || []

  defp call_position(nil), do: "not called"
  defp call_position(index), do: "call #{index + 1}"

  defp drawn_sheet?(call), do: call["name"] == "draw_sheet" and call["error"] == false

  defp scripted_calls(ctx) do
    ctx
    |> turn_log()
    |> Enum.group_by(&Map.get(&1, :left, 0))
    |> Map.new(fn {left, turns} ->
      {left, Enum.flat_map(turns, & &1.calls)}
    end)
  end

  defp note_counts(ctx),
    do:
      Map.new(scripted_calls(ctx), fn {left, calls} ->
        {left, length(Talk.posted_notes(calls))}
      end)

  defp in_range?(count, range),
    do: count >= (range["min"] || 0) and (range["max"] == nil or count <= range["max"])

  defp uncopied_names(drafts),
    do: Enum.map_join(drafts, "; ", &"#{Enum.join(&1["objects"], ", ")} in #{&1["name"]}")

  defp copies(project) do
    case File.read(Project.path(project, "drafts/copies.jsonl")) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: "drafts/copies.jsonl"
    end
  end

  ## Fit

  # check_fit's answer and its pairs: other (the mover), part (the body), status,
  # the rest of the line, and the closest distance at rest.
  defp fit(project, mcp) do
    case mcp.(project, "check_fit", %{}) do
      {:ok, text} ->
        pairs =
          for [other, part, status, rest] <-
                Regex.scan(~r/^(?:\d+\.|-) (\S+) vs (\S+): (\w+)(.*)$/m, text,
                  capture: :all_but_first
                ) do
            clearance =
              case Regex.run(~r/min clearance (-?\d+(?:\.\d+)?) mm/, rest) do
                [_, mm] -> mm |> Float.parse() |> elem(0)
                nil -> nil
              end

            %{other: other, part: part, status: status, rest: rest, clearance: clearance}
          end

        {:ok, text, pairs}

      {:error, text} ->
        {:error, "check_fit failed: #{first_line(text)}"}
    end
  end

  defp gap({:ok, _text, pairs}, a, b) do
    Enum.find_value(pairs, fn p -> if {p.other, p.part} in [{a, b}, {b, a}], do: p.clearance end)
  end

  defp gap(_fit, _a, _b), do: nil

  ## Held and traced

  defp held_verdict(id, rows, max_proud) do
    case rows
         |> Enum.filter(&(&1["fixture"] == id))
         |> Enum.max_by(&(&1["in_hull"] || -1), fn -> nil end) do
      nil ->
        {false, "#{id}: no part carves it"}

      %{"error" => msg} ->
        {false, "#{id}: #{msg}"}

      %{"part" => part, "in_hull" => inside, "proud_mm" => proud} ->
        share = "#{round(inside * 100)}% inside #{part}"

        cond do
          inside < @inside -> {false, "#{id}: only #{share}'s hull"}
          proud > max_proud -> {false, "#{id}: #{share}, but #{num(proud)} mm above its top"}
          true -> {true, "#{id}: #{share}, top #{num(proud)} mm from its top"}
        end
    end
  end

  defp truth_verdict(%{"fixture" => nil, "name" => name}, _max_play),
    do: {false, "#{name}: no traced fixture overlaps it"}

  defp truth_verdict(row, max_play) do
    %{"name" => name, "fixture" => fixture, "tight" => tight, "play" => play} = row

    thin =
      is_number(row["thickness"]) and
        row["fixture_thickness"] < row["thickness"] - @thickness_slop_mm

    cond do
      tight > @fit_slop_mm ->
        {false, "#{name} (#{fixture}): sticks out of its pocket by #{num(tight)} mm"}

      thin ->
        {false,
         "#{name} (#{fixture}): #{num(row["fixture_thickness"])} mm deep for a #{num(row["thickness"])} mm tool"}

      play > max_play ->
        {false, "#{name} (#{fixture}): fits with #{num(play)} mm of play"}

      true ->
        {true, "#{name} (#{fixture}): fits, #{num(play)} mm of play"}
    end
  end

  # {trace id, fixture id, the traced object}: which fixture carries which
  # outline, from every trace in the project. add_traced copies an outline's
  # points to the micron (ClayWeb.SceneActions.traced_in_scene/2).
  defp traced(project, fixtures) do
    outlines =
      for %Scene.Object{source: %{"type" => "outline", "points" => points}, id: id} <- fixtures,
          do: {id, points}

    project
    |> Project.path("traces/*/outlines.json")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      with {:ok, json} <- File.read(path),
           {:ok, %{"objects" => objects}} when is_list(objects) <- Jason.decode(json) do
        for %{"id" => trace_id, "points" => points} = object <- objects,
            {fixture, own} <- outlines,
            same_ring?(own, points),
            do: {trace_id, fixture, object}
      else
        _ -> []
      end
    end)
    |> Enum.uniq_by(fn {trace_id, fixture, _} -> {trace_id, fixture} end)
  end

  defp same_ring?(a, b) when is_list(a) and is_list(b) and length(a) == length(b) do
    Enum.all?(Enum.zip(a, b), fn
      {[x1, y1], [x2, y2]}
      when is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) ->
        abs(x1 - x2) <= 0.001 and abs(y1 - y2) <= 0.001

      _ ->
        false
    end)
  end

  defp same_ring?(_a, _b), do: false

  # Fixtures a scenario names: by id, library name, or the trace id of their outline.
  defp named(ctx, name), do: Enum.filter(ctx.fixtures, &named?(ctx, &1, name))

  defp named?(ctx, %Scene.Object{id: id} = o, name) do
    id == name or library(o) == name or
      Enum.any?(ctx.traced, fn {trace_id, fixture, _} -> trace_id == name and fixture == id end)
  end

  ## Params

  defp library_defaults do
    with {:ok, json} <- File.read(Application.app_dir(:clay, "priv/library/index.json")),
         {:ok, items} when is_list(items) <- Jason.decode(json) do
      for %{"name" => name, "params" => %{} = params} <- items,
          into: %{},
          do: {name, Map.new(params, fn {k, v} -> {k, v["default"]} end)}
    else
      _ -> %{}
    end
  end

  defp param_value(
         %Scene.Object{source: %{"type" => "library", "name" => name} = s},
         param,
         library
       ),
       do: (s["params"] || %{})[param] || get_in(library, [name, param])

  defp param_value(%Scene.Object{source: %{"type" => "outline"} = s}, "thickness", _library),
    do: s["thickness"] || 10

  defp param_value(%Scene.Object{source: s}, param, _library), do: s[param]

  defp matches?(got, [value, tolerance]) when is_number(got), do: abs(got - value) <= tolerance
  defp matches?(got, want), do: got == want

  defp show_want([value, tolerance]), do: "#{show(value)} ± #{show(tolerance)}"
  defp show_want(value), do: show(value)

  defp show_params(params),
    do: Enum.map_join(params, ", ", fn {k, v} -> "#{k} #{show_want(v)}" end)

  defp show(n) when is_number(n), do: num(n)
  defp show(nil), do: "unset"
  defp show(value), do: to_string(value)

  ## Parts

  defp render_problem(ctx, id) do
    case ctx.rendered[id] do
      nil -> "#{id} never rendered"
      %{"error" => error} when error not in [nil, ""] -> "#{id} doesn't render"
      %{"bbox" => %{}} -> nil
      _ -> "#{id} has no geometry"
    end
  end

  defp scene_error(%{scene: %Scene{error: nil}}), do: []
  defp scene_error(%{scene: %Scene{error: msg}}), do: [msg]

  defp watertight(ctx, id) do
    with nil <- render_problem(ctx, id) do
      case Mesh.topology(Assembly.stl_path(ctx.project, id)) do
        {:ok, %{closed: true, bodies: 1}} ->
          nil

        {:ok, %{closed: closed, bodies: n}} ->
          "#{id}: #{plural(n, "body", "bodies")}#{if closed, do: "", else: ", open edges"}"

        {:error, msg} ->
          "#{id}: #{msg}"
      end
    end
  end

  # clay-py printability's own numbers for the part's walls (docs/SCENES.md):
  # {:ok, area under min, thinnest or nil}. Thickness doesn't depend on how
  # the part lies, so the part is measured as modelled.
  defp thin_walls(ctx, id, min) do
    dir = Path.join(System.tmp_dir!(), "clay_eval_walls_#{System.unique_integer([:positive])}")

    try do
      with nil <- render_problem(ctx, id),
           {:ok, %{"stats" => stats}} <-
             Cli.py([
               "printability",
               "--mesh",
               Assembly.stl_path(ctx.project, id),
               "--out-dir",
               dir,
               "--min-wall",
               to_string(min)
             ]) do
        {:ok, stats["thin_wall_mm2"] || 0, stats["thinnest_mm"]}
      else
        problem when is_binary(problem) -> {:error, problem}
        {:ok, _} -> {:error, "printability gave no stats"}
        {:error, msg} -> {:error, "printability failed: #{msg}"}
      end
    after
      File.rm_rf(dir)
    end
  end

  # Print orientations the agent tried with `printability` (its suggestions),
  # per part. A call without `id` meant the only part.
  defp suggested(ctx) do
    only = match?([_], ctx.parts) && hd(ctx.parts).id

    ctx.facts.calls
    |> Enum.filter(&(&1["name"] == "printability"))
    |> Enum.flat_map(fn %{"input" => input} ->
      with id when is_binary(id) <- input["id"] || only,
           [_, _, _] = rotate <- decode_list(input["rotate"]),
           true <- Enum.all?(rotate, &is_number/1) do
        [{id, rotate}]
      else
        _ -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp decode_list(list) when is_list(list), do: list

  defp decode_list(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> list
      _ -> nil
    end
  end

  defp decode_list(_), do: nil

  # As modelled first, then the agent's, then (with try_rotations) the six faces.
  defp orientations(suggested, all_faces?) do
    ([@as_modelled | suggested] ++ if(all_faces?, do: @axis_rotations, else: []))
    |> Enum.map(fn rotate -> Enum.map(rotate, &normalize/1) end)
    |> Enum.uniq()
  end

  defp normalize(deg) when is_float(deg) and deg == trunc(deg), do: trunc(deg)
  defp normalize(deg), do: deg

  # The first orientation within the limits, or else the least bad one.
  defp best(ctx, id, tries, limits) do
    max_islands = limits["max_islands"] || 0
    max_overhang = limits["max_overhang_area_mm2"]

    Enum.reduce_while(tries, nil, fn rotate, worst ->
      case printability(ctx, id, rotate) do
        {:ok, %{islands: islands, overhang: overhang} = stats} ->
          pass = islands <= max_islands and (max_overhang == nil or overhang <= max_overhang)
          row = %{pass: pass, rank: {islands, overhang}, detail: orientation(rotate, stats)}

          cond do
            pass -> {:halt, row}
            worst == nil or worst.rank == nil or row.rank < worst.rank -> {:cont, row}
            true -> {:cont, worst}
          end

        {:error, msg} ->
          {:cont, worst || %{pass: false, rank: nil, detail: "#{label(rotate)}: #{msg}"}}
      end
    end)
    |> then(fn
      %{pass: true} = row -> row
      row -> %{row | detail: "#{row.detail}, the best of #{plural(length(tries), "orientation")}"}
    end)
  end

  defp printability(ctx, id, rotate) do
    args = if rotate == @as_modelled, do: %{"id" => id}, else: %{"id" => id, "rotate" => rotate}

    case ctx.mcp.(ctx.project, "printability", args) do
      {:ok, text} -> parse_printability(text)
      {:error, text} -> {:error, first_line(text)}
    end
  end

  # The summary of clay-py printability (py/src/clay_py/printability.py).
  defp parse_printability(text) do
    islands =
      case Regex.run(~r/Islands: (\d+)/, text) do
        [_, n] -> String.to_integer(n)
        nil -> if text =~ "Islands: none", do: 0
      end

    overhang =
      case Regex.run(~r/Overhangs steeper than [^:]+: (\d+(?:\.\d+)?) mm²/, text) do
        [_, n] -> n |> Float.parse() |> elem(0)
        nil -> nil
      end

    if islands && overhang,
      do: {:ok, %{islands: islands, overhang: overhang}},
      else: {:error, "can't read printability's summary: #{first_line(text)}"}
  end

  defp orientation(rotate, %{islands: islands, overhang: overhang}),
    do: "#{label(rotate)}, #{plural(islands, "island")}, #{round(overhang)} mm² overhang"

  defp label(@as_modelled), do: "as modelled"
  defp label(rotate), do: "rotate [#{Enum.join(rotate, ", ")}]"

  ## Scene

  defp library(%Scene.Object{source: %{"type" => "library", "name" => name}}), do: name
  defp library(_object), do: nil

  defp ancestors(scene, id) do
    case Scene.get(scene, id) do
      %Scene.Object{parent: parent} when is_binary(parent) -> [parent | ancestors(scene, parent)]
      _ -> []
    end
  end

  ## Words

  defp call_summary(%{"input" => %{"command" => command}}) when is_binary(command), do: command
  defp call_summary(%{"input" => %{"file_path" => path}}) when is_binary(path), do: path
  defp call_summary(%{"input" => input}), do: Jason.encode!(input || %{})

  defp last_sentence(text), do: text |> String.split(~r/(?<=[.!?])\s+/u) |> List.last()

  defp quoted(text) do
    text = text |> String.replace(~r/\s+/u, " ") |> String.trim()
    ~s("#{if String.length(text) > 80, do: String.slice(text, 0, 79) <> "…", else: text}")
  end

  defp first_line(text), do: text |> String.trim() |> String.split("\n") |> hd()

  defp names([]), do: ""
  defp names(objects), do: " (#{Enum.map_join(objects, ", ", & &1.id)})"

  defp num(n) when is_float(n),
    do: n |> Float.round(2) |> then(&if(&1 == trunc(&1), do: trunc(&1), else: &1)) |> to_string()

  defp num(n), do: to_string(n)

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"
  defp plural(1, word, _words), do: "1 #{word}"
  defp plural(n, _word, words), do: "#{n} #{words}"
end
