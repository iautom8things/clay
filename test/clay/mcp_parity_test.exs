defmodule Clay.MCP.ParityTest do
  # Whatever the user can do in the app, the agent can do through a tool, or the
  # table says why not (Clay.MCP.Parity).
  use Clay.TestCase, async: true
  @moduletag area: :mcp

  alias Clay.MCP.{Parity, Tools}

  @root Path.expand("../..", __DIR__)

  # Event names in phx-* bindings ("name" or {@x && "name"}), JS.push and handle_event in
  # the LiveViews and their components; pushEvent in the JS and in colocated hooks.
  @heex ~r/phx-(?:click|submit|change|blur|focus|keydown|keyup|window-keydown|window-keyup|click-away)=(?:"([^"{}]+)"|\{[^}]*?"([^"]+)"\s*\})/
  @push ~r/JS\.push\("([^"]+)"/
  @handle ~r/defp? (?:handle_event|handle_project_event|handle_export_event|handle_laser_event)\("([^"]+)"/
  @js ~r/pushEvent(?:To)?\((?:[^,()]+,\s*)?"([^"]+)"/
  # Examples in docs aren't events.
  @docs ~r/@(?:module)?doc\s+~?[sS]?"""(?s:.*?)"""/

  defp ui_events do
    ex = Path.wildcard(Path.join(@root, "lib/clay_web/**/*.ex"))
    js = Path.wildcard(Path.join(@root, "assets/js/**/*.js"))

    from_ex =
      for file <- ex,
          src = Regex.replace(@docs, File.read!(file), ""),
          re <- [@heex, @push, @handle, @js],
          [_ | groups] <- Regex.scan(re, src),
          name <- groups,
          name != "",
          do: {name, Path.relative_to(file, @root)}

    from_js =
      for file <- js,
          [_, name] <- Regex.scan(@js, File.read!(file)),
          do: {name, Path.relative_to(file, @root)}

    Enum.uniq_by(from_ex ++ from_js, &elem(&1, 0))
  end

  test "every tool the table names exists, and every row is still a UI event" do
    scanned = ui_events()

    missing =
      for {name, file} <- scanned,
          not Map.has_key?(Parity.table(), name),
          do: "#{name} (#{file})"

    assert missing == [], """
    UI events with no row in Clay.MCP.Parity (lib/clay/mcp/parity.ex):
      #{Enum.join(missing, "\n  ")}

    Give the agent a way to do the same (extend a tool with an argument, or add a tool in
    lib/clay/mcp/tools/*.ex) and add `"event" => ["tool", ...]`, or add
    `"event" => {:user_only, "why"}` when only the person at the screen should do it.
    """

    names = Enum.map(scanned, &elem(&1, 0))

    for name <- ~w(send duplicate history_save viewer:snapshot sheet lv:clear-flash),
        do: assert(name in names)

    tools = MapSet.new(Tools.definitions(), & &1.name)
    events = MapSet.new(scanned, &elem(&1, 0))

    for {event, mapping} <- Parity.table() do
      case mapping do
        [_ | _] = names ->
          for name <- names,
              do: assert(name in tools, "#{event} names #{name}, which isn't a tool")

        {:user_only, reason} ->
          assert is_binary(reason) and reason != "", "#{event} needs a reason"
      end

      assert event in events,
             "#{event} is in Clay.MCP.Parity but no UI sends it any more: remove the row"
    end
  end

  @tag spec: "agents.proposals.agent_view"
  test "the agent reads comparisons and every Compare action stays the person's" do
    assert "list_comparisons" in Enum.map(Tools.definitions(), & &1.name)
    refute "list_comparisons" in Tools.worker_profile()

    compare = for {"compare_" <> _ = event, mapping} <- Parity.table(), do: {event, mapping}

    assert compare != []

    for {event, mapping} <- compare,
        do: assert(match?({:user_only, _}, mapping), "#{event} must stay user_only")
  end
end
