defmodule Clay.Eval.Talk do
  @moduledoc """
  What the eval reads from the conversation itself (docs/EVAL.md): the replies
  against docs/AGENT.md's contract for a phone, the tool calls that failed,
  the agent's own file and shell calls that left the project, and section
  looks that faced away from their cut. Pure functions over a run's facts.

  A turn is `%{replies: [text], calls: [call], asked: boolean}`: its assistant
  texts in order, its tool calls (`"name"`, `"input"`, `"error"`, `"result"`),
  and whether it posted an `ask_user` question. Eval runs also retain `left`,
  the number of scripted messages remaining, across question answers,
  each turn's start time `at`, and the main design's `fingerprint` after each turn.
  """

  @type turn :: %{
          optional(:left) => non_neg_integer(),
          optional(:fingerprint) => String.t(),
          optional(:at) => DateTime.t(),
          replies: [String.t()],
          calls: [map()],
          asked: boolean()
        }

  # The agent's own tools that name files: Claude Code's, and the paths of a
  # Codex file change.
  @file_tools ~w(Read Edit MultiEdit Write NotebookEdit Glob Grep LS edit)
  @edits ~w(Edit MultiEdit Write NotebookEdit edit)
  @shells ~w(Bash shell)
  @design Clay.MCP.DraftCalls.design_tools()

  # The named views of `look` (Clay.Assembly.Look): {azimuth, elevation}.
  @views %{
    "iso" => {-60, 30},
    "front" => {-90, 0},
    "back" => {90, 0},
    "right" => {0, 0},
    "left" => {180, 0},
    "top" => {-90, 90},
    "bottom" => {-90, -90}
  }

  @doc "Words in a reply, as the reply-length rule counts them."
  @spec words(String.t()) :: non_neg_integer()
  def words(text), do: text |> String.split() |> length()

  @doc """
  Sentences in a reply: a sentence ends in `.`, `!` or `?` (and any closing
  quote or bracket) before a space, so "0.4 mm" doesn't end one.
  """
  @spec sentences(String.t()) :: non_neg_integer()
  def sentences(text) do
    ~r/(?<=[.!?])["'”’)\]*_]*\s+/u
    |> Regex.split(String.trim(text), trim: true)
    |> length()
  end

  @doc """
  The last replies of turns that asked a question in prose: the reply ends in
  a question mark and the turn posted no `ask_user` question. An offer ("Want
  the numbers?") counts: every choice goes through `ask_user`.
  """
  @spec prose_questions([turn()]) :: [String.t()]
  def prose_questions(turns) do
    for %{replies: [_ | _] = replies, asked: false} <- turns,
        last = List.last(replies),
        last =~ ~r/\?["'”’)\]*_\s]*\z/u,
        do: last
  end

  @doc "Progress notes: every reply before the last one of its turn."
  @spec notes([turn()]) :: [String.t()]
  def notes(turns), do: Enum.flat_map(turns, &Enum.drop(&1.replies, -1))

  @doc "The notes actually posted, excluding rejected calls and the turn's cap response."
  @spec posted_notes([map()]) :: [map()]
  def posted_notes(calls) do
    Enum.filter(calls, fn
      %{"name" => "post_note", "error" => false, "result" => result} ->
        posted_note_result?(result)

      _ ->
        false
    end)
  end

  defp posted_note_result?(result) when is_binary(result) do
    case Regex.run(
           ~r/\A\[Draft ([a-z0-9-]+)\. Bare file names here are under \.clay\/drafts\/\1\/\.\]\n(.*)\z/s,
           result,
           capture: :all_but_first
         ) do
      [id, body] -> Clay.Workpad.Drafts.valid_id?(id) and body == Clay.Workpad.posted()
      nil -> result == Clay.Workpad.posted()
    end
  end

  defp posted_note_result?(_), do: false

  @doc "Whether a call starts modelling: a new object or part, or a write to a .scad file."
  @spec model_call?(map(), Path.t()) :: boolean()
  def model_call?(call, dir \\ File.cwd!())

  def model_call?(%{"name" => name}, _dir) when name in ~w(add_object new_part), do: true

  def model_call?(%{"name" => name} = call, dir) when name in @edits do
    Enum.any?(paths(name, decode(call["input"])), fn path ->
      String.ends_with?(path, ".scad") and inside?(Path.expand(path, dir), dir)
    end)
  end

  # This is a text heuristic, not a shell parser; each captured call is judged alone.
  @shell_write ~r/>\s*[^\n;|&<>]*\.scad\b|\b(?:tee|cp|mv|write_text|write_bytes)\b|\b(?:sed|perl)\b[^\n;|]*\s-[A-Za-z]*i\b|\bopen\s*\([^\n)]*,\s*\\?["'][wa]/
  @temp_path ~r{/(?:private/)?tmp\b|/var/folders\b|\$TMPDIR\b|\bmktemp\b}

  def model_call?(%{"name" => name} = call, _dir) when name in @shells do
    command = decode(call["input"])["command"]

    is_binary(command) and String.contains?(command, ".scad") and
      Regex.match?(@shell_write, command) and not Regex.match?(@temp_path, command)
  end

  def model_call?(_call, _dir), do: false

  @doc "The calls that failed."
  @spec errors([map()]) :: [map()]
  def errors(calls), do: Enum.filter(calls, & &1["error"])

  @doc "Successful draft openings, including drafts later discarded."
  def drafts_opened(calls),
    do: Enum.count(calls, &(&1["name"] == "open_draft" and not &1["error"]))

  @doc "Whether a successful copy targeted the main design."
  def copied_to_main?(call),
    do:
      call["name"] == "copy_objects" and not call["error"] and
        (decode(call["input"]) || %{})["to"] == "main"

  @doc "Blank draft arguments mean the main design, as they do in Clay's tools."
  def main_call?(call), do: (decode(call["input"]) || %{})["draft"] in [nil, "", "null"]

  @doc "Refused design changes on main, excluding print_orientation reads."
  def main_refusals(calls) do
    Enum.filter(calls, fn call ->
      input = decode(call["input"]) || %{}

      call["error"] == true and call["name"] in @design and main_call?(call) and
        (call["name"] != "print_orientation" or Map.has_key?(input, "rotate") or
           Map.has_key?(input, "auto"))
    end)
  end

  @doc "The last scripted message, including its question answers."
  def last_message(turns) do
    groups = Enum.group_by(turns, &Map.get(&1, :left, 0))
    left = groups |> Map.keys() |> Enum.min(fn -> 0 end)
    Map.get(groups, left, [])
  end

  @doc "The last scripted message changed main and copied successfully into it."
  def tweak_through_draft?(turns, baseline) do
    case last_message(turns) do
      [] ->
        false

      [first | _] = last ->
        prior = Enum.take_while(turns, &(Map.get(&1, :left, 0) != Map.get(first, :left, 0)))
        before = if prior == [], do: baseline, else: List.last(prior)[:fingerprint]
        after_tweak = List.last(last)[:fingerprint]

        Map.get(first, :left, 0) == 0 and is_binary(before) and is_binary(after_tweak) and
          before != after_tweak and
          Enum.any?(last, &Enum.any?(&1.calls, fn c -> copied_to_main?(c) end))
    end
  end

  @doc "Main stayed at the setup fingerprint until its first successful copy."
  def main_untouched?(turns, baseline, copies) do
    before_copy =
      if copies == [],
        do: turns,
        else: Enum.take_while(turns, &(not Enum.any?(&1.calls, fn c -> copied_to_main?(c) end)))

    is_binary(baseline) and Enum.all?(before_copy, &(&1[:fingerprint] == baseline)) and
      (copies == [] or hd(copies)["fingerprint_before"] == baseline)
  end

  @doc "Copy changes outside its named objects, family and explicit removals' cleanup."
  def unexpected_copy_changes(copies) do
    for {copy, n} <- Enum.with_index(copies, 1),
        before = copy["before"],
        after_copy = copy["after"],
        id <- Enum.uniq(Map.keys(before) ++ Map.keys(after_copy)),
        before[id] != after_copy[id],
        id not in (copy["objects"] ++
                     copy["family"] ++ (copy["removed"] || []) ++ (copy["removal_changes"] || [])),
        do: "#{id} in copy #{n}"
  end

  @doc "Distinct drafts whose saved chat items contain pictures."
  def pictured_drafts(entries) do
    for %{"kind" => "pad_item", "area_id" => id, "pictures" => [_ | _]} <- entries,
        is_binary(id) and id != "",
        uniq: true,
        do: id
  end

  @doc """
  The paths outside the project `dir` that the agent's own file and shell
  calls named, as `{tool, path}`: the system prompt names nothing outside it
  (docs/AGENT.md). A shell command's paths are its words that look like one
  (absolute, `~` or `..`), except a program's own path and `/dev/...`.
  """
  @spec outside([map()], Path.t()) :: [{String.t(), String.t()}]
  def outside(calls, dir) do
    for %{"name" => name} = call <- calls,
        path <- paths(name, decode(call["input"])),
        full = Path.expand(path, dir),
        not inside?(full, dir),
        not String.starts_with?(full, "/dev/"),
        uniq: true,
        do: {name, path}
  end

  defp paths(name, %{} = input) when name in @file_tools do
    pattern = input["pattern"]

    Enum.filter(
      [input["file_path"], input["notebook_path"], input["path"]] ++
        List.wrap(input["paths"]) ++
        if(is_binary(pattern) and String.starts_with?(pattern, ["/", "~"]),
          do: [pattern],
          else: []
        ),
      &is_binary/1
    )
  end

  defp paths(name, %{"command" => command}) when name in @shells do
    case command do
      list when is_list(list) -> list |> Enum.join(" ") |> command_paths()
      text when is_binary(text) -> command_paths(text)
      _ -> []
    end
  end

  defp paths(_name, _input), do: []

  # A heredoc's body is a program's input (a python script, a file's text), not
  # shell words: its comments (`/* [Block] */`, `//`) and division aren't
  # paths. This is a text heuristic. Bare /2 or /2.5 is division here;
  # numeric root filenames inside a heredoc can be missed.
  @heredoc ~r/<<-?[ \t]*(['"]?)(\w+)\1([^\n]*)\n(.*?)\n[ \t]*\2[ \t]*(?=\n|\z)/s

  defp command_paths(text) do
    bodies = @heredoc |> Regex.scan(text) |> Enum.map(&List.last/1)
    # The rest of the heredoc's line (`> out.txt`) stays shell words.
    shell = Regex.replace(@heredoc, text, "\\3")

    shell_words(shell) ++
      for body <- bodies,
          [word] <- Regex.scan(~r/[^\s;|&()<>'"`,\[\]{}=]+/, body),
          word =~ ~r{\A(/(?!\d+(?:\.\d+)?\z)|~/|\.\./)[\w.\-+@%~][\w.\-+@%/~*]*\z}u,
          do: word
  end

  # The first word of each command names a program, so its path isn't a place
  # the agent looked. A quoted word is a path when it looks like one, else a
  # command of its own (`zsh -lc '...'`).
  defp shell_words(text) do
    ~r/'[^']*'|"(?:\\.|[^"\\])*"|[^\s;|&()<>'"]+|[;|&()\n]+/
    |> Regex.scan(text)
    |> Enum.reduce({[], :program}, fn [word], {found, at} ->
      quoted = String.starts_with?(word, ["'", "\""])
      inner = if quoted, do: String.slice(word, 1..-2//1), else: word

      cond do
        word =~ ~r/\A[;|&()\n]+\z/ -> {found, :program}
        quoted and at != :program and path?(inner) -> {found ++ [inner], :argument}
        quoted -> {found ++ command_paths(inner), :argument}
        at != :program and path?(word) -> {found ++ [word], :argument}
        true -> {found, :argument}
      end
    end)
    |> elem(0)
  end

  # `/*` opens a comment in OpenSCAD and C, as a quoted program's text shows it.
  defp path?(word),
    do: word =~ ~r{\A(/|~/|~\z|\.\.(/|\z))[\w.\-+@%/~*]*\z}u and not (word =~ ~r{\A/\*+\z})

  defp inside?(full, dir), do: full == dir or String.starts_with?(full, dir <> "/")

  @doc """
  Views of the agent's section looks that faced the kept side, which hides
  the cut face: one line each. The section's world axis and kept side come
  from `look`'s own reply when it gives them (a section `in` a part turned on
  the wall), else from the call. A look without `views` or an angle lets Clay
  face the cut itself.
  """
  @spec hidden_cuts([map()]) :: [String.t()]
  def hidden_cuts(calls) do
    for %{"name" => "look"} = call <- calls,
        %{} = input <- [decode(call["input"])],
        %{} = section <- [decode(input["section"])],
        {axis, keep, offset} <- List.wrap(cut(section, call["result"])),
        turned = turned(call["result"]),
        {view, az, el} <- views(input),
        not faces_cut?(axis, keep, az, el),
        not turned?(turned, view),
        do:
          "#{view} of a section keeping #{axis} #{if keep == "above", do: ">=", else: "<="} #{offset}"
  end

  # {world axis, kept side, where}
  defp cut(section, result) do
    world = is_binary(result) && Regex.run(~r/keeping world ([xyz]) (<=|>=) (-?[\d.]+)/, result)
    side = is_binary(result) && Regex.run(~r/keeping the (larger|smaller) ([xyz]) side/, result)
    offset = number(section["offset"])

    cond do
      world ->
        {Enum.at(world, 1), if(Enum.at(world, 2) == ">=", do: "above", else: "below"),
         Enum.at(world, 3)}

      section["in"] != nil ->
        nil

      side ->
        {Enum.at(side, 2), if(Enum.at(side, 1) == "larger", do: "above", else: "below"), offset}

      true ->
        {axis(section["axis"]), if(section["keep"] == "above", do: "above", else: "below"),
         offset}
    end
  end

  # The views look already turned to face the cut ("right turned to Left to
  # face the cut"): the picture shows the cut, so they hid nothing.
  defp turned(result) when is_binary(result) do
    for [_, name] <-
          Regex.scan(~r/(?:\A|; |\n)([^;\n]+?) turned to [^;\n]+? to face the cut/, result),
        do: String.downcase(name)
  end

  defp turned(_result), do: []

  defp turned?(turned, "the " <> view), do: String.trim_trailing(view, " view") in turned
  defp turned?(turned, _angled), do: Enum.any?(turned, &String.starts_with?(&1, "az "))

  defp axis(a) when a in ~w(x y z), do: a
  defp axis(_), do: "z"

  defp views(input) do
    angled = is_number(input["azimuth"]) or is_number(input["elevation"])
    named = decode(input["views"])

    cond do
      angled ->
        az = if is_number(input["azimuth"]), do: input["azimuth"], else: -60
        el = if is_number(input["elevation"]), do: input["elevation"], else: 30
        [{"azimuth #{number(az)}, elevation #{number(el)}", az, el}]

      is_list(named) ->
        for name <- named,
            is_binary(name),
            {az, el} <- List.wrap(@views[String.downcase(name)]),
            do: {"the #{String.downcase(name)} view", az, el}

      true ->
        []
    end
  end

  # The cut face looks toward the side that was cut away; a camera sees it
  # from that side, not edge-on.
  defp faces_cut?(axis, keep, az, el) do
    a = az * :math.pi() / 180
    e = el * :math.pi() / 180

    eye = %{
      "x" => :math.cos(e) * :math.cos(a),
      "y" => :math.cos(e) * :math.sin(a),
      "z" => :math.sin(e)
    }

    if(keep == "above", do: -eye[axis], else: eye[axis]) > 0.1
  end

  # Codex sends nested arguments as JSON strings now and then.
  defp decode(value) when is_map(value) or is_list(value), do: value

  defp decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, value} when is_map(value) or is_list(value) -> value
      _ -> nil
    end
  end

  defp decode(_), do: nil

  defp number(n) when is_float(n) and n == trunc(n), do: trunc(n)
  defp number(n) when is_number(n), do: n
  defp number(_), do: "the middle"
end
