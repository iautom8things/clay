defmodule Clay.Agent.Seen do
  @moduledoc """
  What the agent last saw of its project, so its next local turn hears what
  the user changed in the app since (docs/AGENT.md, "What the user changed in
  the app"). UI edits add nothing to the chat and sessions resume, so without
  this the agent never hears of them.

  The baseline is `.clay/out/agent/seen.json`. Each half is settled where the
  agent's own changes can be told from the user's:

    * the scene's objects and joints after every MCP tool call the agent
      makes (`saw_scene/1`, from `Clay.MCP.Tools`)
    * slider values, the root `.scad` files, the Print mode arrangement and
      the latest History revision when its turn's CLI exits (`port_closed/1`),
      since the agent also writes `.scad` files with its own tools

  `note/1` compares the project with the baseline when a turn starts, and
  `commit/2` makes what it compared the new baseline once the turn has
  opened, whether or not the turn sent its line.

  Hosted Clay has no app edits, so every call is a no-op there. Nothing here
  raises: a failure is logged and costs the agent only the line.
  """

  require Logger

  alias Clay.{History, Plates, Project, Scene, Studio}
  alias Clay.Scene.Object

  # The line names this many changes and counts the rest.
  @shown 6
  @pose ~w(transform parent anchor at)
  @sizes ~w(size d h length thickness)
  @set_aside ".clay/scene.broken-"

  @typedoc "What changed since the baseline (`text`, nil for nothing) and the snapshot it compared."
  @type note :: %{text: String.t() | nil, snapshot: map()}

  @spec path(Project.t()) :: Path.t()
  def path(%Project{} = project), do: Project.path(project, "out/agent/seen.json")

  @doc "The agent saw the scene its MCP tool call left: its objects and joints."
  @spec saw_scene(Project.t()) :: :ok
  def saw_scene(%Project{} = project) do
    # Read under the lock, so the call that writes last read the newest scene.
    guarded(project, fn ->
      update(project, fn seen ->
        case Scene.read(project) do
          {:ok, scene} -> Map.merge(seen, scene_half(scene))
          {:error, _} -> seen
        end
      end)
    end)
  end

  @doc """
  The agent saw the project's files: its sliders, root `.scad` files, plates
  and History.
  """
  @spec saw_files(Project.t()) :: :ok
  def saw_files(%Project{} = project),
    do: guarded(project, fn -> update(project, &Map.merge(&1, files_half(project))) end)

  @doc """
  A local turn's CLI exited, so what it wrote is the agent's: its own Write
  and Edit of `.scad` files and its `set_params` never read as the user's.
  """
  @spec port_closed(Project.t()) :: :ok
  def port_closed(%Project{} = project), do: saw_files(project)

  @doc """
  What the user changed since the agent last looked, as one bracketed line
  for the start of the agent's next message, and the snapshot `commit/2`
  saves. Without a baseline the text is nil, and committing writes the first
  one; a baseline it can't compare with is replaced the same way. Nil when
  hosted.
  """
  @spec note(Project.t()) :: note() | nil
  def note(%Project{} = project) do
    unless Clay.Hosted.enabled?() do
      revisions = History.list(project)
      now = snapshot(project, revisions)
      %{text: text(project, now, revisions), snapshot: now}
    end
  rescue
    error ->
      warn(project, error, __STACKTRACE__)
      nil
  end

  defp text(project, now, revisions) do
    case read(project) do
      {:ok, seen} -> line(items(project, seen, now, revisions))
      :none -> nil
    end
  rescue
    error ->
      warn(project, error, __STACKTRACE__)
      nil
  end

  @doc "Saves the snapshot `note` compared as the new baseline."
  @spec commit(Project.t(), note() | nil) :: :ok
  def commit(_project, nil), do: :ok

  def commit(%Project{} = project, %{snapshot: snapshot}) do
    guarded(project, fn ->
      locked(project, fn ->
        base =
          case read(project) do
            {:ok, seen} -> seen
            :none -> %{}
          end

        write(project, Map.merge(base, snapshot))
      end)
    end)
  end

  ## Snapshots

  # A broken scene leaves its half out, so the baseline keeps what was last seen.
  defp snapshot(project, revisions) do
    loaded = Scene.read(project)
    files = files_half(project, loaded, revisions)

    case loaded do
      {:ok, scene} -> Map.merge(scene_half(scene), files)
      {:error, _} -> files
    end
  end

  defp scene_half(scene) do
    objects = Map.new(scene.objects, &{&1.id, &1 |> Object.to_map() |> Map.drop(~w(id implicit))})
    %{"scene" => objects, "order" => Enum.map(scene.objects, & &1.id), "joints" => scene.joints}
  end

  defp files_half(project), do: files_half(project, Scene.read(project), History.list(project))

  defp files_half(project, loaded, revisions) do
    half = %{
      "files" => files(project),
      "revision" => with([%{"n" => n} | _] <- revisions, do: n, else: (_ -> nil)),
      "fingerprint" => History.fingerprint(project)
    }

    case loaded do
      {:ok, scene} -> Map.put(half, "params", params(project, scene))
      {:error, _} -> half
    end
  end

  # Every scad object's slider values, its source's defines included.
  defp params(project, scene) do
    for %Object{id: id, source: %{"type" => "scad"}} <- scene.objects, into: %{} do
      {id, Map.new(Studio.params(project, id), &{&1.name, &1.value})}
    end
  end

  # Root .scad files, the user's plate arrangement and broken scenes set aside, by hash.
  defp files(project) do
    paths =
      Path.wildcard(Path.join(project.dir, "*.scad")) ++
        [
          Plates.custom_path(project)
          | Path.wildcard(Project.path(project, "scene.broken-*.json"))
        ]

    for path <- paths, File.regular?(path), {:ok, body} <- [File.read(path)], into: %{} do
      hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
      {Path.relative_to(path, project.dir), hash}
    end
  end

  ## The line

  defp line([]), do: nil

  defp line(items) do
    {shown, rest} = Enum.split(items, @shown)
    more = if rest == [], do: [], else: ["and #{length(rest)} more: call scene"]

    "[Clay: since you last looked, the user changed the scene in the app: " <>
      Enum.join(shown ++ more, "; ") <>
      ". Their changes are their design: keep them, and call scene before changing those.]"
  end

  defp items(project, seen, now, revisions) do
    restored = restored(revisions, seen, now["fingerprint"])
    files = seen["files"] || %{}
    custom = Path.relative_to(Plates.custom_path(project), project.dir)

    set_aside? =
      Enum.any?(Map.keys(now["files"]), &(set_aside?(&1) and not is_map_key(files, &1)))

    scene? = is_map_key(now, "scene") and is_map_key(seen, "scene") and not set_aside?
    settings = settings(seen, now)

    List.flatten([
      if(restored, do: "restored version #{restored}", else: []),
      if(set_aside?, do: "set aside a broken scene.json and started fresh", else: []),
      if(scene?, do: objects(seen, now) ++ joints(seen["joints"] || [], now["joints"]), else: []),
      Enum.map(settings, &setting/1),
      if(restored, do: [], else: code(files, now, settings)),
      plates(files[custom], now["files"][custom])
    ])
  end

  defp set_aside?(path), do: String.starts_with?(path, @set_aside)

  ## Objects

  defp objects(seen, now) do
    {old, new} = {seen["scene"], now["scene"]}

    derived =
      for {id, n} <- new, o = old[id], o["derived"] != n["derived"], into: MapSet.new(), do: id

    # A plugin run moves its object's old geometry to a hidden source object: one change.
    folded? = fn o -> o["role"] == "source" and MapSet.member?(derived, o["parent"]) end

    added =
      for {id, o} <- new,
          not is_map_key(old, id),
          folded?.(o),
          into: MapSet.new(),
          do: o["parent"]

    gone = for {id, o} <- old, not is_map_key(new, id), do: {id, o}
    removed = for {_, o} <- gone, folded?.(o), into: MapSet.new(), do: o["parent"]

    changed =
      for id <- now["order"],
          item <- object(id, old[id], new[id], %{added: added, removed: removed}),
          do: item

    changed ++ for {id, o} <- Enum.sort(gone), not folded?.(o), do: "removed #{label(id)}"
  end

  defp object(id, nil, new, runs) do
    cond do
      new["role"] == "source" and MapSet.member?(runs.added, new["parent"]) ->
        []

      new["role"] == "volume" ->
        ["added #{id} (#{added_volume(new)})"]

      true ->
        ["added #{id}"]
    end
  end

  defp object(id, old, new, runs) do
    {old, new} = {without_defines(old), without_defines(new)}
    keys = changed_keys(old, new)
    run? = "derived" in keys
    named = ~w(derived source name visible volume) ++ @pose

    others =
      for key <- Object.fields() ++ (keys -- Object.fields()),
          key in keys,
          key not in named,
          do: key

    List.flatten([
      if(run?, do: run(id, old["derived"], new["derived"], runs), else: []),
      if(Enum.any?(@pose, &(&1 in keys)), do: pose(id, old, new), else: []),
      if("source" in keys and not run?, do: source(id, old["source"], new["source"]), else: []),
      if("volume" in keys, do: volume_change(id, old["volume"], new["volume"]), else: []),
      if("name" in keys, do: "renamed #{id} to #{label(new["name"])}", else: []),
      if("visible" in keys,
        do: if(new["visible"] == false, do: "hid #{id}", else: "showed #{id}"),
        else: []
      ),
      for(key <- others, do: "changed #{id}'s #{label(key)}#{values(old[key], new[key])}")
    ])
  end

  defp added_volume(o) do
    v = o["volume"] || %{}
    parent = o["parent"] || "its part"

    what =
      case v["kind"] do
        "carve" -> "carves #{parent}"
        "add" -> "adds to #{parent}"
        "settings" -> "prints differently on #{parent}"
        "supports" -> "supports on #{parent}"
        "no_supports" -> "no supports on #{parent}"
        other -> "#{other} on #{parent}"
      end

    fit = if is_binary(v["fit"]), do: ", #{v["fit"]} fit", else: ""
    shape = primitive_brief(o["source"])
    if shape, do: "#{what}: #{shape}#{fit}", else: "#{what}#{fit}"
  end

  defp primitive_brief(%{"shape" => "box", "size" => [x, y, z]}), do: "box #{x} x #{y} x #{z}"
  defp primitive_brief(%{"shape" => "cylinder", "d" => d, "h" => h}), do: "cylinder d #{d} h #{h}"
  defp primitive_brief(%{"shape" => "sphere", "d" => d}), do: "sphere d #{d}"
  defp primitive_brief(_), do: nil

  defp volume_change(id, old, new) do
    old = old || %{}
    new = new || %{}

    cond do
      old["kind"] != new["kind"] ->
        case new["kind"] do
          "carve" -> "made #{id} a hole"
          "add" -> "made #{id} a block"
          "settings" -> "changed how #{id} prints"
          "supports" -> "made #{id} enforce supports"
          "no_supports" -> "made #{id} block supports"
          _ -> "changed #{id}'s volume"
        end

      old["fit"] != new["fit"] ->
        "changed #{id}'s fit"

      old["settings"] != new["settings"] ->
        "changed how #{id} prints"

      true ->
        "changed #{id}'s volume"
    end
  end

  defp without_defines(%{"source" => %{} = source} = o),
    do: %{o | "source" => Map.delete(source, "defines")}

  defp without_defines(o), do: o

  # Remove takes the source object back out; a run or a rerun leaves the run's own.
  defp run(id, old, new, runs) do
    if is_map(new) and not MapSet.member?(runs.removed, id),
      do: "ran #{plugin(new)} on #{id}",
      else: "undid #{plugin(old)} on #{id}"
  end

  defp plugin(%{"plugin" => id}) do
    case Clay.Plugins.get(id) do
      %{"title" => title} -> label(title)
      nil -> label(id)
    end
  end

  defp pose(id, old, new) do
    pinned? = old["parent"] != new["parent"] or old["anchor"] != new["anchor"]

    cond do
      pinned? and is_binary(new["parent"]) ->
        "pinned #{id} to #{new["parent"]}#{if is_binary(new["anchor"]), do: "'s #{label(new["anchor"])}"}"

      pinned? and is_binary(old["parent"]) ->
        "unpinned #{id}"

      true ->
        "moved #{id}"
    end
  end

  defp source(id, old, new) do
    if Enum.all?(changed_keys(old, new), &(&1 in @sizes)),
      do: "resized #{id}",
      else: "changed #{id}'s source"
  end

  ## Joints

  defp joints(old, new) do
    {before, now} = {Map.new(old, &{&1["id"], &1}), Map.new(new, &{&1["id"], &1})}

    changed =
      for %{"id" => id} = j <- new, before[id] != j do
        if is_map_key(before, id), do: "changed the joint #{between(j)}", else: joined(j)
      end

    changed ++
      for %{"id" => id} = j <- old, not is_map_key(now, id), do: "removed the joint #{between(j)}"
  end

  defp joined(%{"a" => a, "b" => b}) when is_binary(b), do: "joined #{label(a)} to #{label(b)}"
  defp joined(j), do: "added the joint #{between(j)}"

  defp between(%{"a" => a, "b" => b}) when is_binary(b), do: "between #{label(a)} and #{label(b)}"
  defp between(%{"a" => a}), do: "on #{label(a)}"

  ## Sliders, code and plates

  # A slider is one change whether it moved a file's default or a define.
  defp settings(seen, now) do
    for id <- now["order"] || [], setting <- settings(id, seen, now), do: setting
  end

  defp settings(id, seen, now) do
    params =
      for %{} = values <- [(now["params"] || %{})[id]],
          %{} = old <- [(seen["params"] || %{})[id]],
          {name, value} <- Enum.sort(values),
          is_map_key(old, name) and old[name] != value,
          do: {id, name, old[name], value}

    defines =
      for %{} = o <- [(seen["scene"] || %{})[id]],
          {old, new} = {defines(o), defines(now["scene"][id])},
          name <- Enum.sort(changed_keys(old, new)),
          not Enum.any?(params, &match?({_, ^name, _, _}, &1)),
          do: {id, name, old[name], new[name]}

    params ++ defines
  end

  defp defines(%{"source" => %{"defines" => %{} = defines}}), do: defines
  defp defines(_object), do: %{}

  defp setting({id, name, old, new}), do: "set #{id}'s #{label(name)}#{values(old, new)}"

  # A root .scad that changed with no slider of its own to explain it.
  defp code(files, now, settings) do
    sliders =
      for {id, _, _, _} <- settings,
          %{"source" => %{"file" => file}} <- [(now["scene"] || %{})[id]],
          into: MapSet.new(),
          do: file

    for {path, hash} <- Enum.sort(now["files"]),
        String.ends_with?(path, ".scad"),
        old = files[path],
        old != hash and not MapSet.member?(sliders, path),
        do: "#{label(path)} changed in the app: read it before editing"
  end

  defp plates(same, same), do: []
  defp plates(_old, nil), do: "let Clay arrange the plates again"
  defp plates(_old, _new), do: "arranged the plates in Print mode"

  ## Restores

  # The newest History restore since the baseline that went back past what the
  # agent last saw: to a version from before its last look whose files it
  # didn't see last. Undo after an edit restores the version saved just before
  # the edit, so it is never one; and once the files are what the agent saw,
  # no restore is.
  defp restored(_revisions, %{"fingerprint" => same}, same), do: nil

  defp restored(revisions, seen, now) do
    {since, before} = Enum.split_with(revisions, &(&1["n"] > (seen["revision"] || 0)))
    since = Enum.reject(since, &(&1["label"] == "Before this turn"))
    past = for r <- before, is_binary(r["hash"]), r["hash"] != seen["fingerprint"], do: r
    by_hash = Map.new(Enum.reverse(past), &{&1["hash"], &1["n"]})

    # Newest first: the files now, then for each revision since, the restore
    # it was saved before ("Before restoring #n"), then its own files.
    points =
      [{:files, now, :snapshot}] ++
        Enum.flat_map(since, &[{:restore, restore_of(&1)}, {:files, &1["hash"], kind(&1)}])

    restore_in(points, MapSet.new(past, & &1["n"]), by_hash)
  end

  defp restore_in([], _past, _by_hash), do: nil
  defp restore_in([{:restore, nil} | rest], past, by_hash), do: restore_in(rest, past, by_hash)
  defp restore_in([{:restore, n} | _], past, _by_hash), do: if(MapSet.member?(past, n), do: n)

  # Files that match a version from before the agent's last look are a restore
  # that saved no revision first, as Undo on the turn's card saves none when
  # nothing changed since the turn. Unless a revision since held them first, or
  # they are what an action saved: a plugin's Remove puts back the files from
  # before its run.
  defp restore_in([{:files, hash, kind} | rest], past, by_hash) do
    if kind == :snapshot and is_map_key(by_hash, hash) and
         not Enum.any?(rest, &match?({:files, ^hash, _}, &1)),
       do: by_hash[hash],
       else: restore_in(rest, past, by_hash)
  end

  defp restore_of(%{"source" => "restore", "label" => "Before restoring #" <> n}) do
    case Integer.parse(n) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp restore_of(_revision), do: nil

  # "Before ..." revisions hold the files as they were before a change. The
  # label is all that marks them: History's "Before restoring #n", the
  # checkpoints Clay.Plugins.Run saves before a run or a Remove, and the app's
  # undo points.
  defp kind(%{"label" => "Before " <> _}), do: :snapshot
  defp kind(_revision), do: :result

  ## Values

  defp values(old, new) do
    case {shown(old), shown(new)} do
      {old, new} when is_binary(old) and is_binary(new) -> " #{old} → #{new}"
      _ -> ""
    end
  end

  # Numbers, words, booleans and vectors show; maps don't.
  defp shown(n) when is_float(n) and n == trunc(n), do: Integer.to_string(trunc(n))
  defp shown(n) when is_float(n), do: :erlang.float_to_binary(Float.round(n, 4), [:short])

  defp shown(value) when is_binary(value), do: label(value)
  defp shown(value) when is_integer(value) or is_boolean(value), do: to_string(value)

  defp shown([_ | _] = list),
    do: if(Enum.all?(list, &is_number/1), do: "[#{Enum.map_join(list, ", ", &shown/1)}]")

  defp shown(_value), do: nil

  # A name, value or path as the line shows it: a control character would cut
  # the prompt short and a bracket end the line early, and the agent can read
  # a long one in full with its tools. The scene's own ids and parents are
  # [a-z0-9_]+ already (Scene.read).
  defp label(text),
    do: text |> to_string() |> String.replace(~r/[\x00-\x1f\x7f\[\]]/, " ") |> String.slice(0, 60)

  defp changed_keys(old, new),
    do: Enum.filter(Enum.uniq(Map.keys(old) ++ Map.keys(new)), &(old[&1] != new[&1]))

  ## The file

  defp read(project) do
    with {:ok, json} <- File.read(path(project)),
         {:ok, %{} = seen} <- Jason.decode(json) do
      {:ok, seen}
    else
      _ -> :none
    end
  end

  # Only a baseline that exists: the first one is a whole snapshot (commit/2).
  defp update(project, fun) do
    locked(project, fn ->
      case read(project) do
        {:ok, seen} -> write(project, fun.(seen))
        :none -> :ok
      end
    end)
  end

  defp write(project, seen) do
    path = path(project)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.mkdir_p!(Path.dirname(path))

    try do
      File.write!(tmp, Jason.encode_to_iodata!(seen))
      File.rename!(tmp, path)
    after
      # Gone once renamed: this clears a write that failed.
      File.rm(tmp)
    end
  end

  # The agent's tool calls and the end of its turn write from different processes.
  defp locked(project, fun),
    do: :global.trans({{__MODULE__, project.dir}, self()}, fun, [node()])

  defp guarded(project, fun) do
    unless Clay.Hosted.enabled?(), do: fun.()
    :ok
  rescue
    error ->
      warn(project, error, __STACKTRACE__)
      :ok
  end

  defp warn(project, error, stacktrace) do
    Logger.warning(
      "#{Project.key(project)}: what the agent saw: " <>
        Exception.format(:error, error, stacktrace)
    )
  end
end
