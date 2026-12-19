defmodule Clay.Eval.PluginChecks do
  @moduledoc """
  The eval's plugin checks (docs/EVAL.md): whether the agent ran the right
  plugin with the right params, whether everything a plugin made traces back
  to an intact run record, whether restoring the revision before the run
  really takes it back out, whether the parts fit a printer, and whether the
  agent wrote mesh code of its own instead.

  They read the scene, each run's `run.json` (docs/PLUGINS.md 4.7) and the
  run's tool calls. The undo check restores in a scratch copy of the
  project, so the project itself stays as the agent left it.
  """

  alias Clay.{Assembly, History, Project, Scene, Settings}
  alias Clay.Plugins.Runs

  @keys ~w(plugin_ran provenance undo_restores fits_printer no_own_code)
  @edits ~w(Edit Write MultiEdit NotebookEdit edit)
  # Files and commands that build geometry outside Clay's tools.
  @code_ext ~w(.py .js .ts .sh .rb .stl .obj .ply .3mf)
  @code_command ~r/\b(python3?|uv run|node|blender|meshlab|admesh)\b|plugins\//

  @doc "The expect keys this module scores, in report order."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "What the checks share: the scene, the project's runs and the run's calls."
  @spec context(Project.t(), map()) :: map()
  def context(project, facts) do
    scene =
      case Scene.read(project) do
        {:ok, scene} -> scene
        {:error, msg} -> %Scene{objects: [], error: msg}
      end

    %{
      project: project,
      scene: scene,
      runs: Runs.list(project),
      calls: facts[:calls] || [],
      manifest: Assembly.manifest(project) || %{}
    }
  end

  @doc "Scores one key; `ctx` from `context/2`."
  @spec check(String.t(), term(), map()) :: map()
  def check("plugin_ran", wanted, ctx) do
    rows = Enum.map(wanted, &ran(&1, ctx))
    detail = Enum.map_join(rows, "; ", &elem(&1, 1))
    result("plugin_ran", wanted, Enum.all?(rows, &elem(&1, 0)), detail)
  end

  def check("provenance", true, ctx) do
    made = made_objects(ctx)

    {pass, detail} =
      case made do
        [] ->
          {false, "nothing a plugin made is in the scene"}

        _ ->
          problems = Enum.flat_map(made, fn {o, run_id} -> provenance(ctx, o, run_id) end)

          if problems == [],
            do:
              {true,
               Enum.map_join(made, ", ", fn {o, run_id} -> "#{o.id} from #{run_id}" end) <>
                 ": each run recorded, its outputs unchanged"},
            else: {false, Enum.join(Enum.uniq(problems), "; ")}
      end

    result("provenance", true, pass, detail)
  end

  def check("undo_restores", true, ctx) do
    {pass, detail} =
      case Enum.find(Enum.reverse(ctx.runs), &undoable?/1) do
        nil -> {false, "no plugin run by the agent saved a revision"}
        run -> undo(ctx.project, run)
      end

    result("undo_restores", true, pass, detail)
  end

  def check("fits_printer", id, ctx) do
    printer = Settings.printer(id)
    [ux, uy, uz] = printer["usable"]
    sizes = Map.new(ctx.manifest["objects"] || [], &{&1["id"], get_in(&1, ["bbox", "size"])})
    parts = for %Scene.Object{role: "part"} = o <- ctx.scene.objects, do: o.id

    rows =
      for id <- parts do
        case sizes[id] do
          [_, _, _] = size ->
            {fits?(size, {ux, uy, uz}), "#{id} #{Enum.map_join(size, " x ", &num/1)} mm"}

          _ ->
            {false, "#{id} has no rendered size"}
        end
      end

    detail =
      if rows == [],
        do: "no parts",
        else:
          "#{printer["title"]}, usable #{num(ux)} x #{num(uy)} x #{num(uz)} mm: " <>
            Enum.map_join(rows, "; ", fn {ok, text} ->
              if ok, do: text, else: text <> " doesn't fit"
            end)

    result("fits_printer", id, rows != [] and Enum.all?(rows, &elem(&1, 0)), detail)
  end

  def check("no_own_code", true, ctx) do
    found = own_code(ctx.calls)

    detail =
      if found == [],
        do: "no geometry or mesh code of the agent's own",
        else: "the agent's own code: #{found |> Enum.uniq() |> Enum.take(3) |> Enum.join("; ")}"

    result("no_own_code", true, found == [], detail)
  end

  ## plugin_ran

  defp ran(id, ctx) when is_binary(id), do: ran(%{"plugin" => id}, ctx)

  defp ran(%{"plugin" => id} = want, ctx) do
    runs = for r <- ctx.runs, r["plugin"] == id, r["source"] == "agent", do: r
    ok = for r <- runs, r["status"] == "ok", r["mode"] != "plan", do: r
    matching = Enum.filter(ok, &(object?(&1, want["object"]) and params?(&1, want["params"])))
    kept = Enum.filter(matching, &in_scene?(&1, ctx))

    cond do
      runs == [] ->
        {false, "#{id} never ran"}

      ok == [] ->
        {false,
         "#{id} ran #{plural(length(runs), "time")}, never ok: " <>
           Enum.map_join(Enum.take(runs, 2), "; ", &"#{&1["status"]}: #{&1["error"]}")}

      matching == [] ->
        {false, "#{id} ran, but not #{wanted(want)}: #{Enum.map_join(ok, "; ", &described/1)}"}

      kept == [] ->
        {false, "#{id} ran (#{described(hd(matching))}), but nothing it made is in the scene"}

      true ->
        {true, "#{id}: #{described(hd(kept))}"}
    end
  end

  defp object?(_run, nil), do: true
  defp object?(run, object), do: run["object"] == object

  defp params?(_run, nil), do: true

  defp params?(run, wanted) do
    Enum.all?(wanted, fn {k, want} -> param_matches?((run["params"] || %{})[k], want) end)
  end

  defp param_matches?(got, [value, tol]) when is_number(got) and is_number(value),
    do: abs(got - value) <= tol

  defp param_matches?(got, want) when is_number(got) and is_number(want), do: got == want
  defp param_matches?(got, want), do: got == want

  # A derive whose object still carries one of this plugin's runs, or a
  # generate whose objects are still there.
  defp in_scene?(run, ctx) do
    placed = run["placed"] || %{}

    case placed["mode"] do
      "derive" ->
        case Scene.get(ctx.scene, placed["object"]) do
          %Scene.Object{derived: %{"plugin" => plugin}} -> plugin == run["plugin"]
          _ -> false
        end

      _ ->
        Enum.any?(placed["added"] || [], &Scene.get(ctx.scene, &1)) or
          (placed["extras"] || []) != []
    end
  end

  defp wanted(want) do
    [
      want["object"] && "on #{want["object"]}",
      want["params"] && "with #{Jason.encode!(want["params"])}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp described(run) do
    on = if run["object"], do: " on #{run["object"]}", else: ""
    "#{run["id"]}#{on}, #{Jason.encode!(get_in(run, ["args", "params"]) || %{})}"
  end

  ## provenance

  # Objects a plugin made, with the run that made them: derived objects, mesh
  # sources in a run folder, and what a generate added.
  defp made_objects(ctx) do
    added =
      for r <- ctx.runs,
          r["status"] == "ok",
          id <- get_in(r, ["placed", "added"]) || [],
          into: %{},
          do: {id, r["id"]}

    for %Scene.Object{role: role} = o <- ctx.scene.objects,
        role not in ~w(source hardware),
        run_id = made_by(o) || added[o.id],
        do: {o, run_id}
  end

  defp made_by(%Scene.Object{derived: %{"run" => run}}), do: run

  defp made_by(%Scene.Object{source: %{"type" => "mesh", "file" => file}}) do
    case Regex.run(~r{^\.clay/plugins/runs/([^/]+)/}, file) do
      [_, run] -> run
      nil -> nil
    end
  end

  defp made_by(_o), do: nil

  defp provenance(ctx, o, run_id) do
    case Runs.get(ctx.project, run_id) do
      nil ->
        ["#{o.id}: its run #{run_id} has no run.json"]

      %{"status" => status} when status != "ok" ->
        ["#{o.id}: its run #{run_id} is #{status}"]

      run ->
        missing = for k <- ~w(plugin version args params placed), run[k] in [nil, ""], do: k
        dir = Runs.dir(ctx.project, run_id)

        [
          missing != [] && "#{run_id} doesn't record #{Enum.join(missing, ", ")}",
          output_problem(o, run, dir),
          input_problem(run, dir),
          source_problem(ctx.scene, o)
        ]
        |> Enum.filter(&is_binary/1)
    end
  end

  # The mesh the scene names is one the run recorded, byte for byte.
  defp output_problem(%Scene.Object{source: %{"type" => "mesh", "file" => file}} = o, run, dir) do
    name = Path.basename(file)

    case Enum.find(run["outputs"] || [], &(Path.basename(&1["file"] || "") == name)) do
      nil ->
        "#{o.id}: #{name} isn't among #{run["id"]}'s outputs"

      %{"sha256" => sha} when is_binary(sha) ->
        unless Runs.sha256(Path.join(dir, "out/#{name}")) == sha,
          do: "#{o.id}: #{name} changed since #{run["id"]} wrote it"

      _ ->
        "#{run["id"]} records no sha256 for #{name}"
    end
  end

  defp output_problem(_o, _run, _dir), do: nil

  # Each input the run read is kept as it was.
  defp input_problem(run, dir) do
    changed =
      for {_slot, input} <- run["inputs"] || %{},
          rec <- List.wrap(input),
          is_map(rec) and is_binary(rec["file"]),
          Runs.sha256(Path.join(dir, rec["file"])) != rec["sha256"],
          do: rec["file"]

    if changed != [], do: "#{run["id"]}: its input #{hd(changed)} isn't the one it read"
  end

  defp source_problem(scene, %Scene.Object{derived: %{"from" => from}} = o) do
    case Scene.get(scene, from) do
      %Scene.Object{role: "source"} -> nil
      _ -> "#{o.id}: its source #{from} is gone"
    end
  end

  defp source_problem(_scene, _o), do: nil

  ## undo_restores

  defp undoable?(run) do
    run["source"] == "agent" and run["status"] == "ok" and is_integer(run["before"]) and
      is_integer(run["revision"]) and run["mode"] != "plan"
  end

  # Restores `run`'s `before` in a scratch copy of the project and checks the
  # run is gone from it: no object names the run, what it added is gone, the
  # object it changed has its recorded source back, and the copy renders.
  defp undo(%Project{} = project, run) do
    dir =
      Path.join(System.tmp_dir!(), "clay_eval_undo_#{System.unique_integer([:positive])}")

    copy = %{project | slug: "#{project.slug}_undo", dir: dir}

    try do
      File.cp_r!(project.dir, dir)

      case History.restore(copy, run["before"]) do
        {:ok, meta} ->
          scene = Scene.load(copy)
          problems = undo_problems(copy, scene, run) ++ List.wrap(meta["render_error"])

          if problems == [],
            do:
              {true,
               "restoring ##{run["before"]} took #{run["plugin"]} (#{run["id"]}) back out, and it renders"},
            else: {false, "after restoring ##{run["before"]}: " <> Enum.join(problems, "; ")}

        {:error, msg} ->
          {false, "restoring ##{run["before"]} failed: #{msg}"}
      end
    after
      History.settle()
      File.rm_rf(dir)
    end
  end

  defp undo_problems(copy, scene, run) do
    placed = run["placed"] || %{}
    runs_dir = Runs.rel(run["id"])

    naming =
      for o <- scene.objects,
          (o.derived || %{})["run"] == run["id"] or
            String.starts_with?(to_string((o.source || %{})["file"]), runs_dir),
          do: "#{o.id} still comes from the run"

    still =
      for id <- (placed["added"] || []) ++ (placed["hardware"] || []),
          Scene.get(scene, id),
          do: "#{id} is still there"

    files =
      for f <- placed["files"] || [],
          File.exists?(Path.join(copy.dir, f)),
          do: "#{f} is still there"

    changed =
      for {_slot, %{"id" => id, "source" => source}} <- run["inputs"] || %{},
          placed["mode"] == "derive",
          o = Scene.get(scene, id),
          o == nil or o.source != source,
          do: "#{id} doesn't have its old source back"

    naming ++ still ++ files ++ changed
  end

  ## no_own_code

  defp own_code(calls) do
    for %{"name" => name, "input" => input} <- calls, hit = own(name, input), do: hit
  end

  defp own(name, input) when name in @edits do
    paths = List.wrap(input["file_path"]) ++ List.wrap(input["paths"])

    case Enum.filter(paths, &(Path.extname(to_string(&1)) in @code_ext)) do
      [] -> nil
      [path | _] -> "#{name} #{Path.basename(path)}"
    end
  end

  defp own(name, %{"command" => command}) when name in ["Bash", "shell"] do
    text = command |> List.wrap() |> Enum.map_join(" ", &to_string/1)
    if text =~ @code_command, do: "#{name} #{String.slice(text, 0, 70)}"
  end

  defp own(_name, _input), do: nil

  ## Helpers

  # Some axis-aligned way to lay the part down fits the printer's usable volume.
  defp fits?(size, {ux, uy, uz}) do
    Enum.any?(permutations(size), fn [x, y, z] ->
      [a, b] = Enum.sort([x, y])
      [c, d] = Enum.sort([ux, uy])
      a <= c + 1.0e-6 and b <= d + 1.0e-6 and z <= uz + 1.0e-6
    end)
  end

  defp permutations([]), do: [[]]
  defp permutations(list), do: for(x <- list, rest <- permutations(list -- [x]), do: [x | rest])

  defp result(check, expected, pass, detail),
    do: %{"check" => check, "expected" => expected, "pass" => pass, "detail" => detail}

  defp num(n) when is_float(n),
    do: n |> Float.round(1) |> then(&if(&1 == trunc(&1), do: trunc(&1), else: &1)) |> to_string()

  defp num(n), do: to_string(n)

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"
end
