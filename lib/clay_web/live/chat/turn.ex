defmodule ClayWeb.Chat.Turn do
  @moduledoc """
  One requested agent turn, with its work, usage and retained material.
  Legacy logs without boundaries keep their consecutive activity grouping.

  A turn is a chat stream item of kind `"activity"`: the tool entries it
  grouped (`"tools"`), the narration lines among them (`"lines"`,
  `Clay.Agent.Narrator`), when it started (`"since"`, the message or reply
  before it), when it ended (`"ended"`, nil while it runs) and its `"state"`.
  A running turn may carry `"live"`, what the agent is doing this moment
  (`Clay.Agent.Activity.view/1`). Its id comes from its first entry, so the
  item mounted from the log and the one built live from `{:chat, entry}`
  messages are the same DOM node. New logs record turn boundaries before the
  first tool; old logs keep their first-entry identity.

  Each tool maps to a phrase in plain words; object ids become the scene's
  names at render time. With narration the line reads the newest line and
  its steps are the narration; without, they are the tools' phrases. Tool
  names and arguments only show under Show log.
  """
  use ClayWeb, :html

  # Tools that leave no step: the question card is the step.
  @hidden ~w(ask_user post_note list_drafts discard_draft)

  @members ~w(tool narration pad_item)
  defguard is_member(kind) when kind in @members

  ## The data

  @doc "Whether a chat entry belongs in a turn: a tool call or a line of narration."
  def member?(%{"kind" => kind}), do: is_member(kind)
  def member?(_entry), do: false

  @doc "A new running turn with its first tool or narration entry."
  def new(%{"kind" => kind} = entry, since) when is_member(kind) do
    add(
      %{
        "kind" => "activity",
        "id" => "activity-#{entry["id"]}",
        "tools" => [],
        "lines" => [],
        "since" => since || entry["at"],
        "ended" => nil,
        "state" => "working"
      },
      entry
    )
  end

  def start(entry) do
    %{
      "kind" => "activity",
      "id" => "activity-#{entry["id"]}",
      "turn_id" => entry["id"],
      "tools" => [],
      "lines" => [],
      "since" => entry["at"],
      "ended" => nil,
      "state" => "working"
    }
  end

  @doc "Adds a tool or narration entry to a running turn."
  def add(turn, %{"kind" => "status", "usage" => usage} = entry) when is_map(usage) do
    turn
    |> Map.put("usage_entry", entry)
    |> Map.update("usage_entries", [entry], fn rows ->
      Enum.reject(rows, &(&1["id"] == entry["id"])) ++ [entry]
    end)
  end

  def add(turn, %{"pending_drafts" => drafts}), do: Map.put(turn, "pending_drafts", drafts)

  def add(turn, %{"kind" => "narration"} = line),
    do: Map.update(turn, "lines", [line], &(&1 ++ [line]))

  def add(turn, %{"kind" => "pad_item"} = item) do
    pad =
      turn["pad"] ||
        %{"recent" => [], "pictures" => 0, "notes" => 0, "problems" => 0, "first" => item["id"]}

    pad =
      pad
      |> Map.update!("recent", &Enum.take(&1 ++ [item], -6))
      |> Map.update!("pictures", &(&1 + length(item["pictures"] || [])))
      |> Map.update!("notes", &(&1 + if(item["note"], do: 1, else: 0)))
      |> Map.update!(
        "problems",
        &(&1 +
            if(item["note"] == "problem" or get_in(item, ["check", "tone"]) == "fail",
              do: 1,
              else: 0
            ))
      )
      |> Map.put("last", item["id"])
      |> Map.put("last_at", item["at"])
      |> Map.update("items", 1, &(&1 + 1))
      |> add_area(item)

    turn =
      if is_binary(item["copy_summary"]) or is_binary(item["copy_warning"]) do
        {tools, _} =
          Enum.map_reduce(Enum.reverse(turn["tools"]), false, fn tool, found ->
            if not found and tool["name"] == "copy_objects",
              do: {Map.merge(tool, Map.take(item, ~w(copy_summary copy_warning))), true},
              else: {tool, found}
          end)

        Map.put(turn, "tools", Enum.reverse(tools))
      else
        turn
      end

    Map.put(turn, "pad", pad)
  end

  def add(%{"tools" => tools} = turn, tool), do: %{turn | "tools" => tools ++ [tool]}

  defp add_area(pad, %{"area_id" => id, "area_name" => name}) when is_binary(id) do
    seen = Map.get(pad, "area_ids", MapSet.new()) |> MapSet.put(id)
    areas = Map.get(pad, "areas", [])

    areas =
      if length(areas) < 8 and not Enum.any?(areas, &(&1["id"] == id)),
        do: areas ++ [%{"id" => id, "name" => name}],
        else: areas

    Map.merge(pad, %{"areas" => areas, "area_count" => MapSet.size(seen), "area_ids" => seen})
  end

  defp add_area(pad, _item), do: pad

  @doc "Ends a turn at `at` (ISO 8601), or now."
  def close(turn, at \\ nil)
  def close(%{"stopped" => true} = turn, _at), do: turn
  def close(%{"complete" => true} = turn, _at), do: turn

  def close(turn, at) do
    turn
    |> Map.delete("live")
    |> Map.merge(%{"ended" => at || DateTime.to_iso8601(DateTime.utc_now()), "state" => "done"})
  end

  @doc """
  Groups recorded turn boundaries into stable cards. Queued text and replies
  remain after the card while tools and material keep joining it. Old logs use
  consecutive tool entries, starting at the entry before them. With
  `running: true` a turn that ends the log is still running. Pictures arriving
  after Stop belong to that closed activity; a new request or CLI work starts another.
  """
  def group(entries, opts \\ []) do
    {acc, run, _prev, comments} =
      Enum.reduce(entries, {[], nil, nil, []}, fn
        %{"kind" => "turn_start"} = entry, {acc, run, _prev, comments} ->
          acc = if run, do: comments ++ [close(run, entry["at"]) | acc], else: comments ++ acc
          {acc, start(entry), entry, []}

        %{"kind" => "turn_end", "turn_id" => id} = entry,
        {acc, %{"turn_id" => id} = run, prev, comments} ->
          {acc, run |> close(entry["at"]) |> Map.put("complete", true), prev, comments}

        %{"kind" => "turn_end"}, state ->
          state

        %{"kind" => "user", "queued" => true} = entry, {acc, run, prev, comments}
        when not is_nil(run) ->
          {acc, run, prev, [entry | comments]}

        %{"kind" => "status", "text" => "Stopped."} = entry,
        {acc, %{"turn_id" => _} = run, prev, comments} ->
          {acc, run |> close(entry["at"]) |> Map.put("stopped", true), prev, [entry | comments]}

        %{"kind" => "status", "usage" => %{}, "turn_id" => tid} = entry,
        {acc, %{"turn_id" => tid} = run, prev, comments}
        when is_binary(tid) ->
          {acc, add(run, entry), prev, comments}

        %{"kind" => "status", "usage" => %{}, "turn_id" => tid} = entry,
        {acc, run, prev, comments}
        when is_binary(tid) ->
          {attach_usage_to_turn(acc, tid, entry), run, prev, comments}

        %{"kind" => "status", "usage" => %{}} = entry,
        {acc, %{"turn_id" => _} = run, prev, comments} ->
          {acc, add(run, entry), prev, comments}

        %{"pending_drafts" => _} = entry, {acc, %{"turn_id" => _} = run, prev, comments} ->
          {acc, add(run, entry), prev, comments}

        %{"kind" => kind} = entry,
        {acc, %{"turn_id" => _, "state" => "working"} = run, prev, comments}
        when not is_member(kind) ->
          {acc, run, prev, [entry | comments]}

        %{"kind" => "status", "text" => "Stopped."} = entry, {acc, run, _prev, comments} ->
          case stopped_run(acc, run, entry["at"]) do
            {acc, nil, _} -> {[entry | acc], nil, entry, comments}
            {acc, run, after_turn} -> {acc, run, entry, [entry | comments ++ after_turn]}
          end

        %{"kind" => "pad_item"} = entry, {acc, %{"turn_id" => _} = run, prev, comments} ->
          {acc, add(run, entry), prev, comments}

        %{"kind" => kind} = entry, {acc, %{"stopped" => true} = run, _prev, comments}
        when kind in ~w(status note assistant revision fit_claim) ->
          {acc, run, entry, [entry | comments]}

        %{"kind" => kind} = entry, {acc, %{"stopped" => true} = run, prev, comments}
        when kind in ~w(tool narration) ->
          {comments ++ [run | acc], new(entry, prev && prev["at"]), prev, []}

        %{"kind" => "pad_comment"} = entry, {acc, nil, prev, comments} ->
          {[entry | acc], nil, prev, comments}

        %{"kind" => "pad_comment"} = entry, {acc, run, prev, comments} ->
          {acc, run, prev, [entry | comments]}

        %{"kind" => kind} = entry, {acc, nil, prev, comments} when is_member(kind) ->
          {acc, new(entry, prev && prev["at"]), prev, comments}

        %{"kind" => kind} = entry, {acc, run, prev, comments} when is_member(kind) ->
          {acc, add(run, entry), prev, comments}

        entry, {acc, nil, _prev, []} ->
          {[entry | acc], nil, entry, []}

        entry, {acc, run, _prev, comments} ->
          {[entry | comments ++ [close(run, ended_at(run, entry)) | acc]], nil, entry, []}
      end)

    acc =
      case run do
        nil ->
          acc

        run ->
          turn = if opts[:running] || run["complete"], do: run, else: close(run, last_at(run))
          comments ++ [turn | acc]
      end

    Enum.reverse(acc)
  end

  defp stopped_run(acc, nil, _at) do
    {after_turn, before_turn} =
      Enum.split_while(acc, &(&1["kind"] not in ~w(activity user)))

    case before_turn do
      [%{"kind" => "activity"} = turn | older] ->
        {older, Map.put(turn, "stopped", true), after_turn}

      _ ->
        {acc, nil, []}
    end
  end

  defp stopped_run(acc, run, at), do: {acc, run |> close(at) |> Map.put("stopped", true), []}

  defp attach_usage_to_turn(acc, tid, entry) do
    {updated, found?} =
      Enum.map_reduce(acc, false, fn
        %{"kind" => "activity", "turn_id" => ^tid} = turn, false -> {add(turn, entry), true}
        item, found -> {item, found}
      end)

    if found?, do: updated, else: [entry | acc]
  end

  defp ended_at(run, entry) do
    last = last_at(run)
    if entry["at"] && later?(entry["at"], last), do: entry["at"], else: last
  end

  defp last_at(turn) do
    (Enum.map(turn["tools"] ++ (turn["lines"] || []), & &1["at"]) ++
       [get_in(turn, ["pad", "last_at"])])
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> nil end)
  end

  defp later?(_a, nil), do: true
  defp later?(a, b), do: seconds(b, a) > 0

  ## Phrases

  @doc """
  What a tool call is doing, as `{now, done, kind}`: the phrase while it runs,
  the phrase once it ran, and the kind the turn's summary counts. `names` maps
  object ids to the scene's names. Nil for a tool that shows no step.
  """
  def phrase(%{"name" => name} = tool, names \\ %{}) do
    summary = tool["summary"] || ""

    cond do
      name in @hidden ->
        nil

      name in ~w(read_file read_text_file view_file Read) and mcp_schema_summary?(summary) ->
        nil

      name == "copy_objects" and is_binary(tool["copy_summary"]) ->
        {"Copying the parts", tool["copy_summary"], :edit}

      true ->
        phrase(name, summary, names)
    end
  end

  defp mcp_schema_summary?(summary), do: Clay.Agent.Antigravity.mcp_schema_path?(summary)

  defp phrase("draw_sheet", _s, _n), do: {"Drawing it up", "Drew it up", :look}

  defp phrase("open_draft", _s, _n), do: {"Opening a draft", "Opened a draft", :edit}

  defp phrase("copy_objects", _s, _n), do: {"Copying the parts", "Copied the parts", :edit}

  defp phrase("render", s, n),
    do: {"Rendering #{thing(s, n)}", "Rendered #{thing(s, n)}", :render}

  defp phrase(look, s, _n) when look in ~w(look show_user) do
    angles = s |> String.split(" · ") |> hd() |> String.split(",") |> length()

    cond do
      s =~ "section" -> {"Looking at a cross-section", "Looked at a cross-section", :look}
      angles > 1 and not (s =~ "az ") -> angles_phrase(angles)
      true -> {"Looking at it", "Looked at it", :look}
    end
  end

  defp phrase("show_image", _s, _n), do: {"Showing you a picture", "Showed you a picture", :look}

  defp phrase("check_fit", _s, _n),
    do: {"Checking how the parts fit", "Checked how the parts fit", :fit}

  defp phrase("printability", s, n),
    do:
      {"Checking #{thing(s, n)} prints as it is", "Checked #{thing(s, n)} prints", :printability}

  defp phrase("check_assembly", _s, _n),
    do: {"Checking how it holds together", "Checked how it holds together", :assembly}

  defp phrase("variants", s, _n) do
    case s |> String.split(" · ") |> List.last() |> String.split(" / ") |> length() do
      n when n > 1 -> {"Drawing #{n} options", "Drew #{n} options", :variants}
      _ -> {"Drawing options", "Drew options", :variants}
    end
  end

  defp phrase("set_params", s, _n) do
    case params(s) do
      [] -> {"Changing the settings", "Changed the settings", :params}
      [{name, value}] -> {"Setting #{name} to #{value}", "Set #{name} to #{value}", :params}
      many -> {"Changing #{words(many)}", "Changed #{words(many)}", :params}
    end
  end

  defp phrase("update_object", s, n),
    do: {"Changing #{thing(s, n)}", "Changed #{thing(s, n)}", :params}

  defp phrase("add_object", s, n) do
    case volume(s) do
      {"carve", part} ->
        {"Carving #{thing(part, n)}", "Carved #{thing(part, n)}", :add}

      {"add", part} ->
        {"Adding to #{thing(part, n)}", "Added to #{thing(part, n)}", :add}

      {kind, part} when kind in ~w(settings supports no_supports) ->
        {"Changing how #{thing(part, n)} prints", "Changed how #{thing(part, n)} prints", :add}

      nil ->
        adding(s, n)
    end
  end

  defp phrase(add, s, n) when add in ~w(new_part add_hardware add_traced), do: adding(s, n)

  defp phrase("remove_object", s, n),
    do: {"Removing #{thing(s, n)}", "Removed #{thing(s, n)}", :add}

  defp phrase("measure", s, n),
    do: {"Measuring #{thing(s, n)}", "Measured #{thing(s, n)}", :measure}

  defp phrase(joint, _s, _n) when joint in ~w(pin joint set_motion),
    do: {"Connecting the parts", "Connected the parts", :joints}

  defp phrase("print_orientation", _s, _n),
    do: {"Choosing how it lies on the bed", "Chose how it lies on the bed", :printability}

  defp phrase("plugin_run", _s, _n), do: {"Running a plugin", "Ran a plugin", :plugin}

  defp phrase(p, _s, _n) when p in ~w(plugin_describe plugins_search),
    do: {"Looking through the plugins", "Looked through the plugins", :read}

  defp phrase(lib, _s, _n) when lib in ~w(hardware_catalog library templates),
    do: {"Looking through the library", "Looked through the library", :read}

  defp phrase("export_print", _s, _n),
    do: {"Slicing the print files", "Sliced the print files", :export}

  defp phrase(g, _s, _n) when g in ~w(guide edit_guide export_guide),
    do: {"Drawing the assembly guide", "Drew the assembly guide", :guide}

  defp phrase(ref, _s, _n)
       when ref in ~w(build_reference get_reference compare_to_reference rescale_reference),
       do: {"Comparing with the reference", "Compared with the reference", :look}

  defp phrase(t, _s, _n) when t in ~w(trace mat),
    do: {"Tracing the outline", "Traced the outline", :add}

  defp phrase("restore", _s, _n),
    do: {"Going back to an earlier version", "Went back to an earlier version", :edit}

  defp phrase(read, _s, _n) when read in ~w(scene project_status history diff bom),
    do: {"Reading the project", "Read the project", :read}

  defp phrase(edit, _s, _n)
       when edit in ~w(Edit Write MultiEdit NotebookEdit edit apply_patch write_file edit_file replace_file_content multi_replace_file_content),
       do: {"Editing the model", "Edited the model", :edit}

  defp phrase(read, _s, _n)
       when read in ~w(Read Grep Glob LS read_file view_file grep_search find_by_name list_dir),
       do: {"Looking through the files", "Looked through the files", :read}

  defp phrase(sh, _s, _n) when sh in ~w(Bash shell run_command),
    do: {"Running a check", "Ran a check", :bash}

  defp phrase(web, _s, _n) when web in ~w(WebSearch WebFetch),
    do: {"Looking it up", "Looked it up", :read}

  defp phrase(_other, _s, _n), do: {"Working on it", "Worked on it", :other}

  defp adding(s, n),
    do: {"Adding #{thing(s, n, "a part")}", "Added #{thing(s, n, "a part")}", :add}

  defp angles_phrase(n),
    do: {"Looking at it from #{n} angles", "Looked at it from #{n} angles", :look}

  # The object a call is about is the first part of its summary (Backend.tool_summary/1).
  defp thing(summary, names, fallback \\ "the model") do
    case summary |> String.split(" · ") |> hd() |> String.trim() do
      "" ->
        fallback

      id ->
        case Map.get(names, id) do
          nil -> if id =~ ~r/\A[a-z0-9_]+\z/, do: "the " <> humanize(id), else: fallback
          name -> "the " <> lower_first(name)
        end
    end
  end

  # What a volume does and to which part, from its "carve stand", "add stand",
  # "settings stand", "supports stand" or "no_supports stand" token (Backend.tool_summary/1).
  defp volume(summary) do
    with [kind, part] <-
           Regex.run(
             ~r/(?:\A| · )(carve|add|settings|supports|no_supports) ([a-z0-9_]+)(?= · |\z)/,
             summary,
             capture: :all_but_first
           ),
         do: {kind, part}
  end

  # "stand · height = 95, cap = false" -> [{"height", "95"}, {"cap", "off"}]
  defp params(summary) do
    summary
    |> String.split(" · ")
    |> Enum.flat_map(
      &Regex.scan(~r/(?:^|, )([a-z][a-z0-9_]*) = ([^,]+)/, &1, capture: :all_but_first)
    )
    |> Enum.map(fn [name, value] -> {humanize(name), value_word(String.trim(value))} end)
  end

  defp value_word(v) when v in ~w(true 1), do: "on"
  defp value_word(v) when v in ~w(false 0), do: "off"
  defp value_word(v), do: String.trim(v, "\"")

  defp words(params) do
    names = Enum.map(params, &elem(&1, 0))
    Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)
  end

  # The summary leads with what changed the model, then the checks, then the reading.
  @summary_order ~w(export plugin variants edit params add joints fit assembly printability guide render look measure read bash other)a

  @doc """
  The turn's steps: its narration lines, each lasting until the next, or
  without narration its tool calls, where consecutive calls with the same
  phrase merge. Each has its state and duration; the last step of a running
  turn is `now`.
  """
  def steps(turn, names \\ %{})

  def steps(%{"lines" => [_ | _] = lines} = turn, _names) do
    ends = Enum.map(tl(lines), & &1["at"]) ++ [turn["ended"]]

    lines
    |> Enum.zip(ends)
    |> Enum.map(fn {line, ended} ->
      %{now: line["text"], done: line["text"], kind: :narration, secs: seconds(line["at"], ended)}
    end)
    |> mark_now(turn["state"])
  end

  def steps(turn, names), do: tool_steps(turn, names)

  defp tool_steps(%{"tools" => []}, _names), do: []

  defp tool_steps(%{"tools" => tools} = turn, names) do
    ends = Enum.map(tl(tools), & &1["at"]) ++ [turn["ended"]]

    tools
    |> Enum.zip(ends)
    |> Enum.flat_map(fn {tool, ended} ->
      case phrase(tool, names) do
        nil ->
          []

        {now, done, kind} ->
          [%{now: now, done: done, kind: kind, secs: seconds(tool["at"], ended)}]
      end
    end)
    |> Enum.chunk_by(& &1.done)
    |> Enum.map(fn [first | _] = same ->
      %{first | secs: same |> Enum.map(& &1.secs) |> Enum.reject(&is_nil/1) |> Enum.sum()}
    end)
    |> mark_now(turn["state"])
  end

  defp mark_now([], _state), do: []

  defp mark_now(steps, "working") do
    {done, [last]} = Enum.split(steps, -1)
    Enum.map(done, &Map.put(&1, :state, "done")) ++ [Map.put(last, :state, "now")]
  end

  defp mark_now(steps, _state), do: Enum.map(steps, &Map.put(&1, :state, "done"))

  @doc """
  The head of the line: the newest narration or current step while it runs,
  then how long it took and what its tools did.
  """
  def label(turn, names \\ %{}) do
    case turn["state"] do
      "working" ->
        if long_thinking?(turn["live"]) do
          "Working out the design"
        else
          case List.last(steps(turn, names)) do
            nil -> "Thinking"
            step -> step.now
          end
        end

      _ ->
        secs = seconds(turn["since"], turn["ended"]) || 0

        summary =
          if turn["turn_id"] && turn["tools"] == [],
            do: "no recorded steps",
            else: summary(tool_steps(turn, names))

        "Worked for #{duration(secs)} · #{summary}"
    end
  end

  @doc """
  What the agent is doing this moment, in words, from a live view
  (`Clay.Agent.Activity.view/1`), as `{text, since}`: `since` (unix ms)
  ticks beside it while the phase lasts. Nil when there's nothing to add,
  as for a tool whose phrase says nothing more than "Working on it".
  """
  def detail(live, names \\ %{})

  def detail(%{"phase" => "thinking", "since" => since} = live, _names) do
    tokens =
      case live["tokens"] do
        n when is_integer(n) and n >= 1000 -> " · #{div(n, 1000)}k tokens"
        n when is_integer(n) and n > 0 -> " · #{n} tokens"
        _ -> ""
      end

    {"Thinking it through" <> tokens, since}
  end

  def detail(%{"phase" => "waiting", "since" => since}, _names),
    do: {"Waiting on the model", since}

  def detail(%{"phase" => "writing", "tool" => tool} = live, _names)
      when tool in ~w(Write Edit MultiEdit) do
    case live["lines"] do
      n when is_integer(n) and n > 1 -> {"Writing the model · #{n} lines", nil}
      _ -> {"Writing the model", nil}
    end
  end

  def detail(%{"phase" => "running", "tool" => tool, "since" => since} = live, names)
      when is_binary(tool) do
    case phrase(%{"name" => tool, "summary" => live["target"] || ""}, names) do
      {"Working on it", _, _} -> nil
      {now, _, _} -> {now, since}
      nil -> nil
    end
  end

  def detail(%{"phase" => "replying"}, _names), do: {"Writing the reply", nil}

  def detail(%{"phase" => "retrying"} = live, _names) do
    case {live["attempt"], live["max"]} do
      {a, m} when is_integer(a) and is_integer(m) ->
        {"The model is busy, trying again (#{a} of #{m})", nil}

      _ ->
        {"The model is busy, trying again", nil}
    end
  end

  def detail(_live, _names), do: nil

  defp long_thinking?(%{"phase" => "thinking", "since" => since}) when is_integer(since),
    do: System.system_time(:millisecond) - since >= 90_000

  defp long_thinking?(_), do: false

  defp summary([]), do: "no changes"

  defp summary(steps) do
    steps
    |> Enum.sort_by(&Enum.find_index(@summary_order, fn kind -> kind == &1.kind end))
    |> Enum.map(&lower_first(&1.done))
    |> Enum.uniq()
    |> Enum.take(2)
    |> Enum.join(" and ")
  end

  @doc "A duration in seconds in words: 8 s, 41 s, 2 min 5 s, 1 h 2 min."
  def duration(secs) when secs < 60, do: "#{secs} s"

  def duration(secs) when secs < 600 and rem(secs, 60) != 0,
    do: "#{div(secs, 60)} min #{rem(secs, 60)} s"

  def duration(secs) when secs < 3600, do: "#{div(secs, 60)} min"
  def duration(secs), do: "#{div(secs, 3600)} h #{div(rem(secs, 3600), 60)} min"

  defp seconds(nil, _), do: nil
  defp seconds(_, nil), do: nil

  defp seconds(from, to) do
    with {:ok, a, _} <- DateTime.from_iso8601(from),
         {:ok, b, _} <- DateTime.from_iso8601(to) do
      max(0, DateTime.diff(b, a))
    else
      _ -> nil
    end
  end

  @doc "`ball_left` reads as \"ball left\"."
  def humanize(id), do: id |> String.replace(~r/[_-]+/, " ") |> String.trim()

  defp lower_first(<<a::utf8, b::utf8, rest::binary>> = name) do
    if String.upcase(<<b::utf8>>) == <<b::utf8>>,
      do: name,
      else: String.downcase(<<a::utf8>>) <> <<b::utf8>> <> rest
  end

  defp lower_first(name), do: name

  defp live_call_steps([], _names), do: []

  defp live_call_steps(calls, names) when is_list(calls) do
    Enum.flat_map(calls, fn call ->
      tool = call["tool"] || ""
      target = call["target"] || ""

      case phrase(%{"name" => tool, "summary" => target}, names) do
        nil ->
          []

        {now, done, kind} ->
          {now, done} =
            if tool in ~w(read_file read_text_file view_file Read) and target != "",
              do: {"Reading", "Read"},
              else: {now, done}

          state =
            case call["state"] do
              "running" -> "now"
              "failed" -> "failed"
              _ -> "done"
            end

          secs =
            if is_integer(call["started_at"]) and is_integer(call["ended_at"]),
              do: max(0, div(call["ended_at"] - call["started_at"], 1000))

          [
            %{
              now: now,
              done: done,
              kind: kind,
              state: state,
              secs: secs,
              call_id: call["id"],
              tool: tool,
              preview: if(target != "", do: target),
              started_at: call["started_at"]
            }
          ]
      end
    end)
  end

  defp step_meta(%{state: "failed", secs: secs}) when is_integer(secs),
    do: "#{duration(secs)} · Failed"

  defp step_meta(%{state: "failed"}), do: "Failed"
  defp step_meta(%{state: "done", secs: secs}) when is_integer(secs), do: duration(secs)
  defp step_meta(_step), do: nil

  ## The line

  attr :project, :map, default: %{}
  attr :turn, :map, required: true
  attr :names, :map, default: %{}

  @doc """
  The activity line for a turn: working with the current step and the time
  ticking in the browser, then "Worked for 41 s · checked the fit". A tap
  lists the steps; Show log under them lists the raw calls (level 3).
  """
  def line(assigns) do
    working = assigns.turn["state"] == "working"
    label = label(assigns.turn, assigns.names)

    detail =
      case working && detail(assigns.turn["live"], assigns.names) do
        {^label, _since} -> nil
        detail -> detail || nil
      end

    live_calls =
      if working,
        do: live_call_steps(get_in(assigns.turn, ["live", "calls"]) || [], assigns.names),
        else: []

    assigns =
      assign(assigns,
        chapters: tool_steps(assigns.turn, assigns.names) |> Enum.take(8),
        steps: if(live_calls != [], do: live_calls, else: steps(assigns.turn, assigns.names)),
        label: label,
        working: working,
        detail: detail,
        long_thinking: working and long_thinking?(assigns.turn["live"]),
        narrated: (assigns.turn["lines"] || []) != [],
        copy_warnings:
          for(
            tool <- assigns.turn["tools"],
            is_binary(tool["copy_warning"]),
            do: tool["copy_warning"]
          )
      )

    ~H"""
    <article id={"card-#{@turn["id"]}"} class="kc-turn-card" aria-label="Agent turn">
      <header class="kc-turn-header">
        <span>Turn</span>
        <span :if={@working} class="kc-turn-live">Live</span>
        <.badge :if={@turn["stopped"]} tone="neutral">Stopped</.badge>
      </header>
      <div
        id={"chapters-#{@turn["id"]}"}
        class="kc-turn-chapters"
        aria-label="Turn summary"
        phx-hook=".CueChapters"
        phx-update="ignore"
        data-project={Map.get(@project, :id)}
        data-cue-turn={@turn["turn_id"]}
        data-summary={Jason.encode!(@chapters)}
        data-working={to_string(@working)}
      >
        <span :for={chapter <- @chapters} class="kc-turn-chapter">
          {if chapter.state == "now", do: chapter.now, else: chapter.done}
        </span>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CueChapters">
        import {turnCardHook} from "@/js/studio/turn_card.js"
        export default turnCardHook
      </script>
      <.activity_line
        id={"turn-#{@turn["id"]}"}
        state={@turn["state"]}
        open={@working}
        label={@label}
        since={@working && @turn["since"]}
        detail={@detail && elem(@detail, 0)}
        detail_since={@detail && elem(@detail, 1)}
        class={["kc-turn", @narrated && "kc-turn-narrated"]}
      >
        <:step
          :for={step <- @steps}
          label={if step.state == "now", do: step.now, else: step.done}
          state={step.state}
          call_id={step[:call_id]}
          tool={step[:tool]}
          preview={step[:preview]}
          since={step[:state] == "now" && step[:started_at]}
          elapsed_id={step[:call_id] && "call-t-#{@turn["id"]}-#{:erlang.phash2(step[:call_id])}"}
          meta={step_meta(step)}
        />
        <:tray :if={@turn["pad"] || @long_thinking || @copy_warnings != []}>
          <p
            :for={{warning, index} <- Enum.with_index(@copy_warnings)}
            id={"turn-#{@turn["id"]}-copy-warning-#{index}"}
            class="kc-footnote"
            role="status"
          >
            {warning}
          </p>
          <p :if={@long_thinking} id={"turn-#{@turn["id"]}-thinking-help"} class="kc-footnote">
            Big designs can take several minutes to think through. Stop starts the thinking over.
          </p>
          <ClayWeb.Chat.Pad.strip
            :if={@turn["pad"] && @working}
            turn={@turn}
            project={@project}
            names={@names}
          />
          <ClayWeb.Chat.Pad.row :if={@turn["pad"] && !@working} turn={@turn} />
        </:tray>
        <details class="kc-rawlog" phx-mounted={JS.ignore_attributes(["open"])}>
          <summary>Show log</summary>
          <ol>
            <li :for={tool <- @turn["tools"]}>
              <span class="kc-rawlog-name">{tool["name"]}</span> {tool["summary"]}
            </li>
          </ol>
        </details>
      </.activity_line>
      <p :if={@turn["turn_id"] && !@turn["usage_entry"] && !ClayWeb.ChatOnly.on?()} class="kc-status">
        Usage not reported yet
      </p>
      <ClayWeb.ChatComponents.usage_meter
        :for={entry <- @turn["usage_entries"] || []}
        :if={!ClayWeb.ChatOnly.on?()}
        entry={entry}
      />
      <div :if={@turn["pending_drafts"]} class="kc-turn-pending" aria-label="Draft work">
        <div :for={draft <- @turn["pending_drafts"]} class="kc-turn-pending-row">
          <.badge tone="neutral">
            {Enum.join(draft["parts"] || draft["objects"], ", ")} · {draft["name"]} · Not in Main
          </.badge>
          <.button
            id={"take-#{@turn["id"]}-#{draft["id"]}"}
            variant="plain"
            size="sm"
            disabled={@working}
            phx-click="quick"
            phx-value-prompt={"Copy #{Enum.join(draft["objects"], ", ")} from the draft #{draft["name"]} (#{draft["id"]}) into Main."}
            title="Ask the agent to copy these draft parts into Main"
          >
            Take
          </.button>
        </div>
      </div>
    </article>
    """
  end

  attr :id, :string, required: true
  attr :since, :string, default: nil
  attr :label, :string, default: "Thinking"
  attr :live, :map, default: nil, doc: "Clay.Agent.Activity.view/1"

  @doc """
  The line before the first tool call or narration of a turn: "Thinking",
  with the time ticking, and what the agent is doing under it.
  """
  def thinking(assigns) do
    assigns =
      assign(assigns,
        label:
          if(long_thinking?(assigns.live), do: "Working out the design", else: assigns.label),
        long_thinking: long_thinking?(assigns.live),
        detail:
          case detail(assigns.live) do
            {"Thinking it through", _since} when assigns.label == "Thinking" -> nil
            detail -> detail
          end
      )

    ~H"""
    <.activity_line
      id={@id}
      state="working"
      label={@label}
      since={@since}
      detail={@detail && elem(@detail, 0)}
      detail_since={@detail && elem(@detail, 1)}
      class="kc-turn"
    />
    <p :if={@long_thinking} id={"#{@id}-thinking-help"} class="kc-footnote">
      Big designs can take several minutes to think through. Stop starts the thinking over.
    </p>
    """
  end
end
