defmodule Clay.Eval.Scenario do
  @moduledoc """
  A scripted design task, `priv/eval/<name>.json` (docs/EVAL.md): the scene to
  start from, the user's messages, how to answer the agent's questions, and
  what the result must satisfy.

  Loading checks everything up front, unknown keys included, so a typo such
  as `"watertigth"` fails before any agent runs instead of skipping a check.
  """

  @enforce_keys [:name, :file]
  defstruct [
    :name,
    :title,
    :file,
    metadata: %{},
    setup: %{},
    turns: [],
    answers: [],
    max_turns: 6,
    expect: %{}
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          title: String.t(),
          file: Path.t(),
          metadata: map(),
          setup: map(),
          turns: [String.t()],
          answers: [%{when: String.t(), regex: Regex.t() | :any, reply: String.t()}],
          max_turns: pos_integer(),
          expect: map()
        }

  @keys ~w(name title setup turns answers max_turns expect metadata)
  @setup_keys ~w(scene files media attach synth_mat synth3d_mat)
  @expect_keys ~w(parts fixtures_include fixture_params fit held supported watertight thin_walls
                  printable uses_negative hung_on trace_truth joints_cover_parts joint_types
                  assembly_checked assembly_errors warnings_asked advice_reported no_unasked_turns hardware holes_from_catalog
                  export guide no_script_export compliant_library flex_measured no_flex_sizes
                  snaps_on_connectors flex_kinds no_order_question plugin_ran provenance undo_restores
                  fits_printer no_own_code drafts_opened main_untouched_until_copy copy_only_named
                  copies_into_main drafts_left_max draft_pictures_min tools_used notes_posted notes_on_tweaks_max
                  tweak_through_draft main_refusals_max tool_calls_max uncopied_max
                  sheet_before_model sheets_on_tweaks_max reply_words_max
                  reply_sentences_max prose_questions_max progress_notes_max tool_errors_max
                  outside_project_max hidden_cuts_max max_minutes)
  @booleans ~w(watertight uses_negative joints_cover_parts assembly_checked warnings_asked advice_reported no_unasked_turns
               holes_from_catalog no_script_export provenance undo_restores no_own_code
               compliant_library flex_measured no_flex_sizes snaps_on_connectors no_order_question
               sheet_before_model main_untouched_until_copy copy_only_named tweak_through_draft)
  @printable_keys ~w(max_islands max_overhang_area_mm2 try_rotations)
  @counts ~w(prose_questions_max progress_notes_max tool_errors_max outside_project_max
              hidden_cuts_max assembly_errors notes_on_tweaks_max sheets_on_tweaks_max
              drafts_left_max draft_pictures_min main_refusals_max tool_calls_max uncopied_max)

  # docs/AGENT.md's contract holds in every scenario unless it says otherwise;
  # `false` turns a check off.
  @defaults %{
    "reply_words_max" => 60,
    "reply_sentences_max" => 3,
    "prose_questions_max" => 0,
    "progress_notes_max" => 1,
    "tool_errors_max" => 0,
    "outside_project_max" => 0,
    "hidden_cuts_max" => 0,
    "uncopied_max" => 0
  }
  @name ~r/\A[a-z0-9_]+\z/

  @doc "Saves a Compare request and its fork-point files under ~/.clay/evals, without changing the project."
  @spec from_round(map(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def from_round(round, name), do: Clay.Eval.RoundScenario.save(round, name)

  @doc """
  The scenarios in `dir`, sorted by name; with `only`, just those names, and
  an error for a name that has no file. Media paths resolve against `root`.
  """
  @spec load_all(Path.t(), [String.t()] | nil, Path.t()) :: {:ok, [t()]} | {:error, String.t()}
  def load_all(dir, only, root) do
    files = dir |> Path.join("*.json") |> Path.wildcard() |> Enum.sort()
    names = Enum.map(files, &Path.basename(&1, ".json"))

    case only && Enum.reject(only, &(&1 in names)) do
      [_ | _] = missing ->
        {:error,
         "No scenario #{Enum.join(missing, ", ")} in #{dir} (there are: #{Enum.join(names, ", ")})."}

      _ ->
        files
        |> Enum.filter(&(only == nil or Path.basename(&1, ".json") in only))
        |> Enum.map(&load(&1, root))
        |> collect(dir)
    end
  end

  defp collect([], dir), do: {:error, "No scenarios in #{dir}."}

  defp collect(results, _dir) do
    case for {:error, msg} <- results, do: msg do
      [] -> {:ok, for({:ok, scenario} <- results, do: scenario)}
      errors -> {:error, Enum.join(errors, "\n")}
    end
  end

  @doc "One scenario file, checked. Relative media paths resolve against `root`."
  @spec load(Path.t(), Path.t()) :: {:ok, t()} | {:error, String.t()}
  def load(path, root) do
    name = Path.basename(path, ".json")

    with {:ok, json} <- read(path),
         {:ok, map} <- decode(json),
         [] <- errors(map, name, root) do
      {:ok, build(map, name, path, root)}
    else
      {:error, msg} -> {:error, "#{Path.basename(path)}: #{msg}"}
      errors -> {:error, "#{Path.basename(path)}: #{Enum.join(errors, "; ")}"}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, :file.format_error(reason) |> to_string()}
    end
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _} -> {:error, "expected a JSON object"}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end

  defp build(map, name, path, root) do
    %__MODULE__{
      name: name,
      title: map["title"] || name,
      file: path,
      metadata: map["metadata"] || %{},
      setup: build_setup(map["setup"] || %{}, root),
      turns: map["turns"],
      answers: Enum.map(map["answers"] || [], &rule/1),
      max_turns: map["max_turns"] || max(6, length(map["turns"])),
      expect: Map.merge(@defaults, map["expect"] || %{})
    }
  end

  @doc "The expectations every scenario has unless it sets them (docs/EVAL.md)."
  @spec defaults() :: map()
  def defaults, do: @defaults

  defp build_setup(setup, root) do
    setup
    |> Map.update("media", [], fn media -> Enum.map(media, &Path.expand(&1, root)) end)
    |> Map.update("attach", [], fn files -> Enum.map(files, &Path.expand(&1, root)) end)
    |> Map.update("files", %{}, fn files ->
      Map.new(files, fn {to, from} -> {to, Path.expand(from, root)} end)
    end)
  end

  defp rule(%{"when" => "*", "reply" => reply}), do: %{when: "*", regex: :any, reply: reply}

  defp rule(%{"when" => pattern, "reply" => reply}),
    do: %{when: pattern, regex: Regex.compile!(pattern, "i"), reply: reply}

  ## Checks

  defp errors(map, name, root) do
    [
      unknown(map, @keys, ""),
      unless(name =~ @name,
        do: "the file name must match [a-z0-9_]+.json, since it names projects"
      ),
      unless(map["name"] in [nil, name],
        do: "name #{inspect(map["name"])} isn't the file's (#{name})"
      ),
      unless(map["title"] == nil or is_binary(map["title"]), do: "title must be a string"),
      unless(map["metadata"] == nil or is_map(map["metadata"]), do: "metadata must be an object"),
      if(is_map(map["metadata"]), do: verdict_error(map["metadata"]["verdict"])),
      turns_error(map["turns"]),
      max_turns_error(map["max_turns"], map["turns"]),
      answers_errors(map["answers"]),
      setup_errors(map["setup"], root),
      expect_errors(map["expect"]),
      truth_error(map["expect"], map["setup"])
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  defp verdict_error(nil), do: nil

  defp verdict_error(%{"kind" => kind, "choices" => choices, "parts" => parts})
       when kind in ~w(mixed partial) and is_map(choices) and is_map(parts) do
    valid =
      map_size(choices) > 0 and
        Enum.all?(choices, fn {id, contender} ->
          is_binary(id) and is_binary(contender) and
            match?(
              %{"contender" => ^contender, "snapshot" => snapshot} when is_binary(snapshot),
              parts[id]
            )
        end) and
        Enum.all?(parts, fn {id, part} ->
          is_binary(id) and is_map(part) and is_binary(part["contender"]) and
            is_binary(part["snapshot"])
        end)

    unless valid, do: "metadata.verdict must retain each chosen part's contender and snapshot"
  end

  defp verdict_error(_),
    do: "metadata.verdict must describe a partial or mixed pick with choices and parts"

  defp unknown(%{} = map, known, prefix) do
    case Map.keys(map) -- known do
      [] -> nil
      keys -> "unknown #{prefix}keys: #{Enum.join(keys, ", ")} (known: #{Enum.join(known, ", ")})"
    end
  end

  defp turns_error([_ | _] = turns) do
    unless Enum.all?(turns, &(is_binary(&1) and String.trim(&1) != "")),
      do: "every turn must be a non-empty string"
  end

  defp turns_error(_), do: "turns must be a list of at least one message"

  defp max_turns_error(nil, _turns), do: nil

  defp max_turns_error(n, turns) when is_integer(n) and n > 0 do
    if is_list(turns) and n < length(turns),
      do: "max_turns (#{n}) is less than the #{length(turns)} scripted turns"
  end

  defp max_turns_error(_n, _turns), do: "max_turns must be a positive integer"

  defp answers_errors(nil), do: nil

  defp answers_errors(rules) when is_list(rules) do
    rules
    |> Enum.with_index(1)
    |> Enum.map(fn {rule, i} -> answer_error(rule, "answers[#{i}]") end)
  end

  defp answers_errors(_), do: "answers must be a list of {\"when\", \"reply\"}"

  defp answer_error(%{"when" => pattern, "reply" => reply} = rule, at)
       when is_binary(pattern) and is_binary(reply) do
    [
      unknown(rule, ~w(when reply), "#{at} "),
      if(pattern != "*", do: regex_error(pattern, at)),
      reply_error(reply, at)
    ]
  end

  defp answer_error(_rule, at), do: "#{at} must be {\"when\": regex or \"*\", \"reply\": text}"

  defp regex_error(pattern, at) do
    case Regex.compile(pattern, "i") do
      {:ok, _} ->
        nil

      {:error, {reason, pos}} ->
        "#{at} when #{inspect(pattern)} isn't a regex: #{reason} at #{pos}"
    end
  end

  defp reply_error(reply, at) do
    cond do
      String.trim(reply) == "" ->
        "#{at} reply is empty"

      String.starts_with?(reply, "option:") and
          not match?(
            {n, ""} when n > 0,
            Integer.parse(String.replace_prefix(reply, "option:", ""))
          ) ->
        "#{at} reply #{inspect(reply)}: option:<n> takes a number from 1"

      true ->
        nil
    end
  end

  defp setup_errors(nil, _root), do: nil

  defp setup_errors(%{} = setup, root) do
    [
      unknown(setup, @setup_keys, "setup "),
      scene_error(setup["scene"]),
      files_errors(setup["files"], root),
      media_errors(setup["media"], root, "media"),
      media_errors(setup["attach"], root, "attach"),
      synth_error(setup["synth_mat"], "synth_mat", "clay_py.synth.photo"),
      synth_error(setup["synth3d_mat"], "synth3d_mat", "clay_py.synth3d.photo"),
      if(setup["synth_mat"] && setup["synth3d_mat"],
        do: "setup has synth_mat and synth3d_mat: one mat photo at a time"
      )
    ]
  end

  defp setup_errors(_setup, _root), do: "setup must be an object"

  defp scene_error(nil), do: nil

  defp scene_error(%{"objects" => objects} = scene) when is_list(objects) do
    unless scene["joints"] == nil or is_list(scene["joints"]),
      do: ~s(setup.scene.joints must be a list of joints)
  end

  defp scene_error(_), do: ~s(setup.scene must be {"objects": [...], "joints"?: [...]})

  # Project files to start from: {"birdhouse.scad": "priv/eval/files/birdhouse.scad"}.
  defp files_errors(nil, _root), do: nil

  defp files_errors(%{} = files, root) do
    for {to, from} <- files do
      cond do
        not is_binary(from) ->
          "setup.files.#{to} must be a path"

        Path.type(to) != :relative or ".." in Path.split(to) ->
          "setup.files: #{to} must stay in the project"

        not File.regular?(Path.expand(from, root)) ->
          "setup.files: no file #{from}"

        true ->
          nil
      end
    end
  end

  defp files_errors(_files, _root), do: ~s(setup.files must be {"name in the project": "path"})

  defp media_errors(nil, _root, _key), do: nil

  defp media_errors(media, root, key) when is_list(media) do
    for path <- media do
      cond do
        not is_binary(path) -> "setup.#{key} entries must be paths"
        not File.regular?(Path.expand(path, root)) -> "setup.#{key}: no file #{path}"
        true -> nil
      end
    end
  end

  defp media_errors(_media, _root, key), do: "setup.#{key} must be a list of paths"

  defp synth_error(nil, _key, _fun), do: nil
  defp synth_error(%{"seed" => seed}, _key, _fun) when is_integer(seed), do: nil

  defp synth_error(_, key, fun),
    do: ~s(setup.#{key} must be {"seed": <integer>, ...} with #{fun}'s other arguments)

  # trace_truth measures against the synthetic photo's own tools.
  defp truth_error(%{"trace_truth" => truth}, setup) when truth not in [nil, false] do
    unless is_map(setup) and (setup["synth_mat"] || setup["synth3d_mat"]),
      do: "expect.trace_truth needs a setup.synth_mat or setup.synth3d_mat photo"
  end

  defp truth_error(_expect, _setup), do: nil

  defp expect_errors(nil), do: nil

  defp expect_errors(%{} = expect) do
    [unknown(expect, @expect_keys, "expect ") | Enum.map(expect, &expect_error/1)]
  end

  defp expect_errors(_), do: "expect must be an object"

  defp expect_error({"parts", %{"min" => n} = parts}) when is_integer(n) and n >= 0,
    do: unknown(parts, ["min"], "expect.parts ")

  defp expect_error({"parts", _}), do: ~s(expect.parts must be {"min": <count>})

  defp expect_error({key, false}) when key in ~w(drafts_opened copies_into_main), do: nil

  defp expect_error({key, range}) when key in ~w(drafts_opened copies_into_main) do
    unless is_map(range) and map_size(range) > 0 and
             Enum.all?(range, fn {k, n} -> k in ~w(min max) and is_integer(n) and n >= 0 end) and
             (range["max"] == nil or range["max"] >= (range["min"] || 0)),
           do: "expect.#{key} must contain min and/or max counts, or false"
  end

  defp expect_error({"notes_posted", %{"min" => min, "max" => max} = range})
       when is_integer(min) and min >= 0 and is_integer(max) and max >= min,
       do: unknown(range, ~w(min max), "expect.notes_posted ")

  defp expect_error({"notes_posted", false}), do: nil

  defp expect_error({"notes_posted", _}),
    do: "expect.notes_posted must be {\"min\": <count>, \"max\": <count at least min>}, or false"

  defp expect_error({key, list}) when key in ~w(fixtures_include tools_used) do
    unless is_list(list) and Enum.all?(list, &is_binary/1),
      do: "expect.#{key} must be a list of names"
  end

  defp expect_error({"plugin_ran", [_ | _] = wanted}) do
    for want <- wanted do
      case want do
        id when is_binary(id) ->
          nil

        %{"plugin" => id} = w when is_binary(id) ->
          [
            unknown(w, ~w(plugin object params), "expect.plugin_ran "),
            unless(w["object"] == nil or is_binary(w["object"]),
              do: "expect.plugin_ran.object must be an object id"
            ),
            unless(w["params"] == nil or is_map(w["params"]),
              do: ~s(expect.plugin_ran.params must be {"param": value or [value, tolerance]})
            )
          ]

        _ ->
          ~s(expect.plugin_ran entries are a plugin id or {"plugin", "object"?, "params"?})
      end
    end
  end

  defp expect_error({"plugin_ran", _}), do: "expect.plugin_ran must be a list of plugins"

  defp expect_error({"fits_printer", id}) do
    unless Map.has_key?(Clay.Settings.printers(), id),
      do:
        "expect.fits_printer must be a printer (#{Enum.join(Map.keys(Clay.Settings.printers()), ", ")})"
  end

  defp expect_error({"fit", "ok"}), do: nil
  defp expect_error({"fit", _}), do: ~s(expect.fit must be "ok")

  defp expect_error({key, value}) when key in @booleans do
    unless is_boolean(value), do: "expect.#{key} must be true or false"
  end

  defp expect_error({"joint_types", types}) do
    unless is_list(types) and Enum.all?(types, &(&1 in Clay.Scene.Joint.types())),
      do:
        "expect.joint_types must be a list of joint types (#{Enum.join(Clay.Scene.Joint.types(), ", ")})"
  end

  defp expect_error({"flex_kinds", kinds}) do
    known = Clay.Scene.Joint.kinds() |> Map.values() |> List.flatten() |> Enum.uniq()

    unless is_list(kinds) and kinds != [] and Enum.all?(kinds, &(&1 in known)),
      do: "expect.flex_kinds must be a list of flex kinds (#{Enum.join(Enum.sort(known), ", ")})"
  end

  defp expect_error({key, value}) when key in ~w(export guide) do
    unless value in ["offered", "done", false], do: ~s(expect.#{key} must be "offered" or "done")
  end

  defp expect_error({"hardware", %{} = hardware}) do
    [
      unknown(hardware, ~w(bom_min fasteners_ok kinds), "expect.hardware "),
      unless(
        hardware["bom_min"] == nil or
          (is_integer(hardware["bom_min"]) and hardware["bom_min"] >= 0),
        do: "expect.hardware.bom_min must be a count"
      ),
      unless(hardware["fasteners_ok"] in [nil, true, false],
        do: "expect.hardware.fasteners_ok must be true or false"
      ),
      names_error(hardware["kinds"], "expect.hardware.kinds")
    ]
  end

  defp expect_error({"hardware", false}), do: nil

  defp expect_error({"hardware", _}),
    do: ~s(expect.hardware must be {"bom_min", "fasteners_ok", "kinds"})

  defp expect_error({"printable", %{} = p}) do
    [
      unknown(p, @printable_keys, "expect.printable "),
      unless(p["max_islands"] == nil or (is_integer(p["max_islands"]) and p["max_islands"] >= 0),
        do: "expect.printable.max_islands must be a count"
      ),
      unless(nonnegative?(p["max_overhang_area_mm2"]),
        do: "expect.printable.max_overhang_area_mm2 must be mm²"
      ),
      unless(p["try_rotations"] in [nil, true, false],
        do: "expect.printable.try_rotations must be true or false"
      )
    ]
  end

  defp expect_error({"printable", _}), do: "expect.printable must be an object"

  defp expect_error({"hung_on", name}) do
    unless is_binary(name) and name != "",
      do: "expect.hung_on must be an object id or library name"
  end

  defp expect_error({"fixture_params", %{} = fixtures}) when map_size(fixtures) > 0 do
    for {name, params} <- fixtures do
      case params do
        %{} when map_size(params) > 0 ->
          for {param, want} <- params,
              not param_value?(want),
              do:
                "expect.fixture_params.#{name}.#{param} must be [value, tolerance], a number or a string"

        _ ->
          ~s(expect.fixture_params.#{name} must be {"param": [value, tolerance], ...})
      end
    end
  end

  defp expect_error({"fixture_params", _}),
    do: ~s(expect.fixture_params must be {"fixture": {"param": [value, tolerance]}})

  defp expect_error({key, true}) when key in ~w(held supported thin_walls trace_truth), do: nil
  defp expect_error({key, false}) when key in ~w(held supported thin_walls trace_truth), do: nil

  defp expect_error({"held", %{} = held}) do
    [
      unknown(held, ~w(max_proud_mm except), "expect.held "),
      unless(held["max_proud_mm"] == nil or is_number(held["max_proud_mm"]),
        do: "expect.held.max_proud_mm must be mm"
      ),
      names_error(held["except"], "expect.held.except")
    ]
  end

  defp expect_error({"supported", %{} = supported}) do
    [
      unknown(supported, ~w(max_gap_mm except), "expect.supported "),
      unless(nonnegative?(supported["max_gap_mm"]), do: "expect.supported.max_gap_mm must be mm"),
      names_error(supported["except"], "expect.supported.except")
    ]
  end

  defp expect_error({"thin_walls", %{} = walls}) do
    [
      unknown(walls, ~w(min_mm max_area_mm2), "expect.thin_walls "),
      unless(walls["min_mm"] == nil or (is_number(walls["min_mm"]) and walls["min_mm"] > 0),
        do: "expect.thin_walls.min_mm must be mm above 0"
      ),
      unless(nonnegative?(walls["max_area_mm2"]),
        do: "expect.thin_walls.max_area_mm2 must be mm²"
      )
    ]
  end

  defp expect_error({"trace_truth", %{} = truth}) do
    [
      unknown(truth, ~w(max_play_mm), "expect.trace_truth "),
      unless(
        truth["max_play_mm"] == nil or
          (is_number(truth["max_play_mm"]) and truth["max_play_mm"] > 0),
        do: "expect.trace_truth.max_play_mm must be mm above 0"
      )
    ]
  end

  defp expect_error({key, _}) when key in ~w(held supported thin_walls trace_truth),
    do: "expect.#{key} must be true, false or an object"

  defp expect_error({key, n}) when key in @counts do
    unless n == false or (is_integer(n) and n >= 0),
      do: "expect.#{key} must be a count, or false"
  end

  defp expect_error({key, n}) when key in ~w(reply_words_max reply_sentences_max max_minutes) do
    unless (n == false and key != "max_minutes") or (is_number(n) and n > 0),
      do: "expect.#{key} must be a positive number#{if key != "max_minutes", do: ", or false"}"
  end

  defp expect_error(_unknown_key), do: nil

  defp param_value?([value, tolerance]),
    do: is_number(value) and is_number(tolerance) and tolerance >= 0

  defp param_value?(value), do: is_number(value) or is_binary(value)

  defp names_error(nil, _at), do: nil

  defp names_error(names, at) do
    unless is_list(names) and Enum.all?(names, &is_binary/1), do: "#{at} must be a list of names"
  end

  defp nonnegative?(nil), do: true
  defp nonnegative?(n), do: is_number(n) and n >= 0

  ## Answers

  @doc """
  The reply to a question entry from chat.jsonl (`"text"`, `"options"`), by the
  first rule whose `when` matches the question, and a note of which rule it
  was. `"first"` and `"option:<n>"` (from 1) send that option's label, as a
  tap on the phone does. With no rule matching, or no such option, it sends
  the first option.
  """
  @spec answer(t(), map()) :: {String.t(), String.t()}
  def answer(%__MODULE__{answers: rules}, question) do
    text = question["text"] || ""
    labels = Enum.map(question["options"] || [], &label/1)
    first = List.first(labels) || "You decide."

    case Enum.find(rules, &(&1.regex == :any or Regex.match?(&1.regex, text))) do
      nil ->
        {first, "no rule matched: the first option"}

      %{when: pattern, reply: reply} ->
        rule = "when #{inspect(pattern)}"

        case option(reply, labels) do
          :literal -> {reply, rule}
          {:ok, label} -> {label, "#{rule}: #{reply}"}
          :none -> {first, "#{rule}: #{reply}, but there's no such option: the first"}
        end
    end
  end

  defp option("first", labels), do: pick(labels, 1)

  defp option("option:" <> n, labels) do
    case Integer.parse(n) do
      {n, ""} -> pick(labels, n)
      _ -> :literal
    end
  end

  defp option(_reply, _labels), do: :literal

  defp pick(labels, n) do
    case Enum.at(labels, n - 1) do
      nil -> :none
      label -> {:ok, label}
    end
  end

  defp label(%{"label" => label}), do: to_string(label)
  defp label(option), do: to_string(option)
end
