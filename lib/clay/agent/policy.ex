defmodule Clay.Agent.Policy do
  @moduledoc """
  The draft rule for one tool call: project facts and the call in, an allow
  or a deny with a plain-words reason out. Main stays read-only to the agent;
  everything else a normal Claude Code or Antigravity run may do is allowed.

  Claude's PreToolUse hook and canUseTool requests (`Clay.Agent.Claude.permission/2`)
  and Antigravity's ACP permission requests (`priv/agent/acp_turn.exs`) all ask
  `decide/2`, so the agents follow the same rule. The ACP script runs in
  its own `elixir` with Clay's ebin on its code path, so everything here but
  `facts/1` uses only the standard library. Nothing here calls the agent
  process, so an answer never waits on the turn that asked.
  """

  @type facts :: %{
          required(:cwd) => Path.t(),
          required(:main_files) => [String.t()],
          required(:write_roots) => [Path.t()],
          required(:mcp_tools) => [String.t()],
          optional(:owner_mode) => boolean(),
          optional(:proposal?) => boolean()
        }

  @typedoc """
  One tool call. `kind` is ACP's vocabulary: `"read"`, `"search"`, `"edit"`,
  `"delete"`, `"execute"`, `"fetch"`, or anything else. `mcp` names the Clay
  tool the call claims to be, `command` is a shell command's text and `cwd`
  the folder it runs in, when the call names one.
  """
  @type call :: %{
          tool: String.t(),
          kind: String.t() | nil,
          paths: [term()],
          mcp: String.t() | nil,
          command: String.t() | nil,
          cwd: String.t() | nil
        }

  @type decision :: {:allow | :deny, String.t()}

  # Claude's and Antigravity's web tools. Agents on Clay Local read the web.
  @web_tools ~w(WebFetch WebSearch search_web read_url_content)

  @doc "Claude's facts for a project: its Main files are read now, so one added mid-turn counts."
  def facts(project) do
    %{
      cwd: project.dir,
      main_files: Clay.Workpad.Drafts.main_files(project),
      write_roots: write_roots(project),
      mcp_tools: [],
      owner_mode: Clay.Hosted.owner_mode?(),
      proposal?: not is_nil(project.parent_id)
    }
  end

  @doc """
  The folders besides the project a turn may write, and the Claude sandbox's
  `allowWrite`: everywhere for a project's own turn, as a normal run may. A
  proposal lives inside its parent's folder, so it keeps to its own temporary
  folder, which keeps the parent's Main out of its reach.
  """
  def write_roots(%{parent_id: nil}), do: ["/"]

  def write_roots(project),
    do: [Clay.Project.path(project, "tmp"), Path.expand("~/.cache/uv")]

  @doc "Facts from the JSON policy file Antigravity's turn reads."
  def from_json(%{"cwd" => cwd} = json) do
    %{
      cwd: cwd,
      main_files: list(json["main_files"]),
      write_roots: list(json["write_roots"]),
      mcp_tools: list(json["mcp_tools"]),
      owner_mode: json["owner_mode"] == true,
      proposal?: json["proposal"] == true
    }
  end

  @doc "A Claude tool call (`tool_name` and `tool_input`) as a call."
  def from_claude(%{"tool_name" => tool} = input) when is_binary(tool) do
    args = if is_map(input["tool_input"]), do: input["tool_input"], else: %{}

    case tool do
      edit when edit in ["Edit", "Write", "MultiEdit"] ->
        call(tool, "edit", [args["file_path"]])

      "NotebookEdit" ->
        call(tool, "edit", [args["notebook_path"]])

      "Bash" ->
        %{call(tool, "execute", []) | command: args["command"]}

      _ ->
        call(tool, nil, [])
    end
  end

  def from_claude(_), do: call("tool", nil, [])

  @doc "An ACP `session/request_permission` tool call as a call."
  def from_acp(tool_call) when is_map(tool_call) do
    meta = if is_map(tool_call["_meta"]), do: tool_call["_meta"], else: %{}
    xai = if is_map(meta["x.ai/tool"]), do: meta["x.ai/tool"], else: %{}
    raw_input = if is_map(tool_call["rawInput"]), do: tool_call["rawInput"], else: %{}
    xai_input = if is_map(xai["input"]), do: xai["input"], else: %{}
    input = if raw_input == %{} and xai_input != %{}, do: xai_input, else: raw_input
    name = tool_call["name"] || xai["name"] || meta["toolName"]

    mcp =
      case {name, meta["serverId"], meta["toolName"], input} do
        {"mcp_clay_" <> tool, _, _, _} ->
          tool

        {"mcp__clay__" <> tool, _, _, _} ->
          tool

        {"clay__" <> tool, _, _, _} ->
          tool

        {_, "clay", tool, _} when is_binary(tool) ->
          String.replace_prefix(tool, "mcp__clay__", "")

        # agy 1.6 sends every MCP call through its call_mcp_tool tool.
        {"call_mcp_tool", _, _, %{"ServerName" => "clay", "ToolName" => tool}}
        when is_binary(tool) ->
          tool

        # Grok sends MCP calls through use_tool with tool_name "clay__<tool>".
        {"use_tool", _, _, %{"tool_name" => "clay__" <> tool}} ->
          tool

        _ ->
          nil
      end

    # A location without a path can't be checked, so it stays and is refused.
    locations =
      for(location <- list(tool_call["locations"]), do: location_path(location)) ++
        for(
          key <- ~w(Path path absolute_path file_path TargetFile),
          is_binary(input[key]),
          do: input[key]
        ) ++
        for %{"type" => "diff", "path" => path} <- list(tool_call["content"]),
            is_binary(path),
            do: path

    kind =
      tool_call["kind"] || xai["kind"] ||
        cond do
          name in ~w(run_terminal_command monitor Bash) -> "execute"
          name in ~w(write_file edit_file apply_patch create_file delete_file) -> "edit"
          true -> nil
        end

    tool = name || kind

    %{
      call(if(is_binary(tool), do: tool, else: "tool"), kind, locations)
      | mcp: mcp,
        command: acp_command(input),
        cwd: Enum.find([input["Cwd"], input["cwd"]], &is_binary/1)
    }
  end

  def from_acp(_), do: call("tool", nil, [])

  @doc "A Grok `_x.ai/hooks/run` pre_tool_use hook payload as a call."
  def from_grok_hook(params) when is_map(params) do
    name = params["toolName"]
    input = if is_map(params["toolInput"]), do: params["toolInput"], else: %{}

    from_acp(%{
      "name" => name,
      "rawInput" => input,
      "locations" => [],
      "content" => []
    })
    |> Map.update!(:cwd, fn cwd -> cwd || if(is_binary(params["cwd"]), do: params["cwd"]) end)
  end

  def from_grok_hook(_), do: call("tool", nil, [])

  defp location_path(%{"path" => path}) when is_binary(path), do: path
  defp location_path(_), do: :unreadable

  # Antigravity's run_command sends CommandLine; other ACP agents send command.
  defp acp_command(input) do
    case Enum.find([input["CommandLine"], input["command"], input["Command"]], &(&1 != nil)) do
      command when is_binary(command) -> command
      [_ | _] = argv -> if Enum.all?(argv, &is_binary/1), do: Enum.join(argv, " ")
      _ -> nil
    end
  end

  defp call(tool, kind, paths) do
    %{
      tool: tool,
      kind: kind,
      paths: Enum.reject(paths, &is_nil/1),
      mcp: nil,
      command: nil,
      cwd: nil
    }
  end

  @doc "Whether the call may run, and why, in words the agent and the person can read."
  @spec decide(facts(), call()) :: decision()
  def decide(facts, call) do
    cond do
      owner_mode?(facts) and not proposal?(facts) ->
        {:allow, "Allowed in owner mode."}

      is_binary(call.mcp) and (owner_mode?(facts) or call.mcp in facts.mcp_tools) ->
        {:allow, "Allowed: a Clay tool."}

      web_read?(call) ->
        {:allow, "Allowed: reading the web."}

      call.kind == "execute" ->
        shell(facts, call)

      call.kind in ["read", "search"] ->
        {:allow, "Allowed: reading changes nothing."}

      call.paths == [] and call.kind in ["edit", "delete", "move"] ->
        {:deny, "Clay couldn't find the file this #{call.tool} changes, so it refused it."}

      call.paths == [] ->
        {:allow, "Allowed: this tool names no file."}

      true ->
        Enum.find_value(call.paths, {:allow, "Allowed by Clay's draft rule."}, fn path ->
          case path(facts, path) do
            :ok -> nil
            {:deny, _} = deny -> deny
          end
        end)
    end
  end

  defp owner_mode?(facts), do: Map.get(facts, :owner_mode, false) == true
  defp proposal?(facts), do: Map.get(facts, :proposal?, false) == true

  # A web read names no file. A web tool that claims to edit, delete or run
  # something, or names a path, gets the draft rule like any other call.
  defp web_read?(%{paths: [], kind: "fetch"}), do: true

  defp web_read?(%{paths: [], kind: kind, tool: tool}),
    do: tool in @web_tools and kind in [nil, "search", "read", "other"]

  defp web_read?(_), do: false

  defp path(facts, path) do
    # Lexical .. through a symlink has different OS semantics from Path.expand.
    safe? =
      is_binary(path) and not String.contains?(path, "\0") and
        ".." not in Path.split(path)

    real = if safe?, do: canonical(Path.expand(path, facts.cwd))
    roots = Enum.map([facts.cwd | facts.write_roots], &canonical/1)
    inside? = is_binary(real) and Enum.any?(roots, &(is_binary(&1) and within?(real, &1)))

    main = if owner_mode?(facts), do: nil, else: main_of(facts, real, path)

    cond do
      not inside? ->
        {:deny,
         "#{shown(path)} is outside this project and its temporary folders, so Clay refused it."}

      is_nil(main) ->
        :ok

      true ->
        {:deny,
         "#{main} is part of the main design, which is read-only while you build. " <>
           "Open a draft with open_draft and write the file in its folder, .clay/drafts/<id>/. " <>
           "Copy it into the design with copy_objects when it is right."}
    end
  end

  @doc """
  The Main file a write to `path` would change, or nil: one of the Main files,
  a link to one, a folder holding one, or any `.scad` in the project's root.
  """
  @spec main_file(facts(), term()) :: String.t() | nil
  def main_file(facts, path) do
    safe? =
      is_binary(path) and not String.contains?(path, "\0") and ".." not in Path.split(path)

    real = if safe?, do: canonical(Path.expand(path, facts.cwd))
    if is_binary(real), do: main_of(facts, real, path)
  end

  defp main_of(facts, real, path) do
    Enum.find(facts.main_files, fn file ->
      protected = canonical(Path.expand(file, facts.cwd))

      is_nil(protected) or real == protected or same_file?(real, protected) or
        (is_binary(real) and within?(protected, real))
    end) || root_scad(real, facts.cwd, path)
  end

  # Every .scad in the project's root is Main, the rule Edit(/*.scad) states,
  # including one the call would create.
  defp root_scad(real, cwd, path) when is_binary(real) do
    if Path.extname(real) == ".scad" and Path.dirname(real) == canonical(cwd),
      do: Path.basename(path)
  end

  defp root_scad(_real, _cwd, _path), do: nil

  # Claude's sandbox refuses every shell write to a Main file. This names the
  # plain ones first, so the agent reads why instead of a bare permission
  # error, and it is the whole check for Antigravity's shell. After a cd, or
  # in another folder, a bare file name says nothing about where it is, so
  # only absolute targets count.
  defp shell(facts, %{command: command} = call) when is_binary(command) do
    if owner_mode?(facts) do
      {:allow, "Allowed in owner mode."}
    else
      moves? =
        Regex.match?(~r/(?:^|[;&|(\s])(?:cd|pushd)(?:\s|$)/, command) or
          (is_binary(call.cwd) and
             canonical(Path.expand(call.cwd, facts.cwd)) != canonical(facts.cwd))

      main =
        Enum.find(facts.main_files, &written(command, file_pattern(&1, facts.cwd, moves?))) ||
          root_scad_written(command, facts.cwd, moves?)

      case main do
        nil ->
          {:allow, "Allowed: shell commands run in Clay's sandbox."}

        main ->
          {:deny,
           "This command writes #{main}, part of the main design, which is read-only while you build. " <>
             "Write the file in a draft's folder, .clay/drafts/<id>/, from open_draft. " <>
             "Copy it into the design with copy_objects when it is right."}
      end
    end
  end

  defp shell(_facts, _command),
    do: {:deny, "Clay couldn't read this shell command, so it refused it."}

  defp file_pattern(main, cwd, moves?) do
    names = if moves?, do: [Path.join(cwd, main)], else: [main, Path.join(cwd, main)]
    names |> Enum.map(&Regex.escape/1) |> Enum.join("|")
  end

  # A shell write to a .scad in the project's root, new or not, writes Main.
  defp root_scad_written(command, cwd, moves?) do
    root = Regex.escape(String.trim_trailing(cwd, "/"))
    prefix = if moves?, do: "#{root}/", else: "(?:#{root}/)?"

    case written(command, ~s{#{prefix}[^\\s/;&|'"()<>]+\\.scad}) do
      nil -> nil
      target -> Path.basename(target)
    end
  end

  # The file a plain shell write targets, when it matches `file`: a redirect,
  # tee, an in-place editor, a removal or move, or the target of a copy.
  defp written(command, file) do
    target = ~s{["']?(?:\\./)?(#{file})["']?(?=$|[\\s;&|)])}
    tail = ~s{[^;&|\\n]*\\s}

    [
      ~r/>>?\|?\s*#{target}/,
      ~r/\btee\b#{tail}#{target}/,
      ~r/\b(?:sed|perl|ruby)\b[^;&|\n]*\s-[A-Za-z]*i#{tail}#{target}/,
      ~r/\b(?:rm|mv|truncate|unlink|shred)\b#{tail}#{target}/,
      ~r/\b(?:cp|ln|install|rsync)\b#{tail}#{target}\s*(?:$|[;&|)])/
    ]
    |> Enum.find_value(fn regex ->
      case Regex.run(regex, command, capture: :all_but_first) do
        [found | _] -> found
        _ -> nil
      end
    end)
  end

  defp shown(path) when is_binary(path), do: String.slice(path, 0, 200)
  defp shown(_), do: "This path"

  defp list(value) when is_list(value), do: value
  defp list(_), do: []

  defp canonical(path) do
    resolved = resolve(Path.split(Path.expand(path)), "/", 0)

    if is_binary(resolved) and :os.type() == {:unix, :darwin},
      do: String.downcase(resolved),
      else: resolved
  end

  defp same_file?(left, right) when is_binary(left) and is_binary(right) do
    with {:ok, a} <- File.stat(left), {:ok, b} <- File.stat(right) do
      {a.inode, a.major_device, a.minor_device} == {b.inode, b.major_device, b.minor_device}
    else
      _ -> false
    end
  end

  defp same_file?(_, _), do: false

  defp resolve(_, _, depth) when depth > 40, do: nil
  defp resolve([], current, _), do: current
  defp resolve(["/" | rest], _current, depth), do: resolve(rest, "/", depth)

  defp resolve([part | rest], current, depth) do
    next = Path.join(current, part)

    case File.read_link(next) do
      {:ok, link} -> resolve(Path.split(Path.expand(link, current)) ++ rest, "/", depth + 1)
      {:error, reason} when reason in [:einval, :enoent] -> resolve(rest, next, depth)
      _ -> nil
    end
  end

  defp within?(file, dir),
    do: file == dir or String.starts_with?(file, String.trim_trailing(dir, "/") <> "/")
end
