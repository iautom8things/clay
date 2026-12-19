defmodule Clay.Workpad do
  @moduledoc "Working pictures from local agent turns, kept apart from the design."

  require Logger
  alias Clay.{Chat, Projects}
  alias Clay.MCP.{DraftCalls, LocalActor}
  alias Clay.Workpad.Drafts

  @unrecorded ~w(Read render export_print export_guide export_laser)
  @path ".clay/workpad"

  def posted, do: "Posted."

  @doc "The local producer identity, resolved against the persisted parent and open draft."
  def studio_context(%{tenant_id: tenant} = project) when is_binary(tenant) do
    unless Clay.Hosted.enabled?() do
      id = Clay.Project.screen_key(project)
      actor = %LocalActor{tenant_id: project.tenant_id, project_id: id}

      with [{_, turn}] when is_binary(turn) <-
             Registry.lookup(Clay.AgentRegistry, {:studio_turn, id}),
           {:ok, parent} <- Projects.get(actor, id),
           {:ok, feed} <- studio_feed(parent, project) do
        %{
          actor: actor,
          project_id: id,
          feed_id: feed,
          turn_id: turn,
          generation: studio_generation(project),
          draft_key: Clay.Project.key(project)
        }
      else
        _ -> nil
      end
    end
  end

  def studio_context(_project), do: nil

  defp studio_feed(parent, %{area: %{id: id}} = project) do
    with {:ok, draft} <- Drafts.project(parent, id),
         true <- draft.dir == project.dir and draft.tenant_id == project.tenant_id,
         do: {:ok, "draft:" <> id},
         else: (_ -> :error)
  end

  defp studio_feed(parent, project) do
    if parent.id == project.id and parent.dir == project.dir, do: {:ok, "main"}, else: :error
  end

  defp studio_generation(project) do
    with {:ok, file} <- Projects.safe_path(project, ".clay/out/studio-generation"),
         {:ok, bytes} <- :file.read_file(file, [:raw]),
         {generation, ""} <- Integer.parse(bytes),
         do: generation,
         else: (_ -> 0)
  end

  @doc "Starts a render generation without changing any geometry cache key."
  def studio_render(project) do
    if context = studio_context(project) do
      generation =
        max(studio_generation(project) + 1, System.unique_integer([:positive, :monotonic]))

      {:ok, file} = Projects.safe_path(project, ".clay/out/studio-generation")
      File.mkdir_p!(Path.dirname(file))
      tmp = file <> ".#{generation}.tmp"

      try do
        File.write!(tmp, Integer.to_string(generation), [:raw])
        File.rename!(tmp, file)
      after
        File.rm(tmp)
      end

      context = %{context | generation: generation}

      case Process.get({__MODULE__, :studio_tool}) do
        %{project_id: project_id, turn_id: turn_id, feed_id: feed_id, tool_call_id: call}
        when project_id == context.project_id and turn_id == context.turn_id and
               feed_id == context.feed_id ->
          Map.put(context, :tool_call_id, call)

        _ ->
          context
      end
    end
  end

  @doc "Carries the initiating local tool identity into its synchronous render admission."
  def with_studio_tool(context, fun) do
    key = {__MODULE__, :studio_tool}
    previous = Process.put(key, context)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @doc """
  Publishes bounded local work. A refused or slow cue is logged and returned,
  never raised: the work it describes has already happened.
  """
  def studio_emit(context, kind, targets, result),
    do: emit(context, kind, targets, result, &Clay.Studio.Cues.publish/3)

  @doc "As `studio_emit/4`, without waiting for admission. For the agent process."
  def studio_cast(context, kind, targets, result),
    do: emit(context, kind, targets, result, &Clay.Studio.Cues.publish_async/3)

  defp emit(nil, _kind, _targets, _result, _publish), do: :ok

  defp emit(context, kind, targets, result, publish) do
    attrs =
      context
      |> Map.take([:turn_id, :feed_id, :generation, :tool_call_id])
      |> Map.merge(%{kind: kind, targets: targets, result: studio_urls(context, result)})

    case publish.(context.actor, context.project_id, attrs) do
      {:error, reason} = error ->
        Logger.warning("studio cue #{kind} refused: #{inspect(reason)}")
        error

      _ ->
        :ok
    end
  end

  defp studio_urls(context, value) when is_map(value),
    do: Map.new(value, fn {key, child} -> {key, studio_urls(context, child)} end)

  defp studio_urls(context, value) when is_list(value),
    do: Enum.map(value, &studio_urls(context, &1))

  defp studio_urls(%{feed_id: "draft:" <> id} = context, value) when is_binary(value) do
    String.replace_prefix(
      value,
      "/files/#{context.draft_key}/",
      "/files/#{context.project_id}/.clay/drafts/#{id}/"
    )
  end

  defp studio_urls(_context, value), do: value

  @doc "Local tool lifecycle; notes remain callouts rather than tool steps."
  def studio_tool(project, name, args, stage, result, started \\ :current)
  def studio_tool(_project, "post_note", _args, _stage, _result, _started), do: nil

  def studio_tool(project, name, args, stage, result, started) do
    feed = if name == "copy_objects", do: args["to"], else: args["draft"]
    context = feed_context(project, feed)

    # A late tool result cannot join a newer queued turn. Read the current
    # generation for this feed, while preserving the original turn boundary.
    context =
      if started == :current or
           (context && started && context.turn_id == started.turn_id), do: context, else: nil

    context =
      if context do
        call =
          cond do
            stage == :start -> Ecto.UUID.generate()
            is_map(started) -> started[:tool_call_id]
            true -> nil
          end

        Map.put(context, :tool_call_id, call)
      end

    kind =
      case {stage, result} do
        {:start, _} -> :tool_started
        {_, %{isError: true}} -> :tool_failed
        _ -> :tool_completed
      end

    targets = studio_tool_targets(args)

    summary = Clay.Agent.Backend.tool_summary(args) |> String.slice(0, 160)
    fields = if summary != "", do: %{tool: name, summary: summary}, else: %{tool: name}

    fields =
      if stage == :end and result.isError do
        message =
          Enum.find_value(result.content, fn
            %{type: "text", text: text} -> String.slice(text, 0, 1000)
            _ -> nil
          end)

        Map.put(fields, :error, message)
      else
        attach_scene_patch(fields, name, args, project, stage, result)
      end

    studio_emit(context, kind, targets, fields)

    if stage == :end and not result.isError do
      event =
        case name do
          "ask_user" -> :ask
          "copy_objects" -> :copy
          _ -> nil
        end

      if event,
        do:
          studio_emit(
            current_generation(context, feed_context(project, feed)),
            event,
            targets,
            Map.merge(fields, Map.take(args, ~w(from to question remove as)))
          )
    end

    context
  end

  defp studio_tool_targets(args) when is_map(args) do
    list =
      cond do
        is_list(args["objects"]) -> args["objects"]
        is_list(args["fit"]) -> args["fit"]
        is_binary(args["id"]) -> [args["id"]]
        is_binary(args["object"]) -> [args["object"]]
        is_binary(args["a"]) or is_binary(args["b"]) -> [args["a"], args["b"]]
        is_binary(args["parent"]) -> [args["parent"]]
        true -> []
      end

    list
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.take(100)
  end

  defp studio_tool_targets(_args), do: []

  defp attach_scene_patch(fields, name, args, project, :end, %{isError: false})
       when name in ~w(update_object pin) do
    with id when is_binary(id) <- args["id"],
         target when not is_nil(target) <- feed_project(project, args["draft"]),
         %{} = patch <- Clay.Assembly.object_patch(target, id) do
      Map.put(fields, :patch, patch)
    else
      _ -> fields
    end
  end

  defp attach_scene_patch(fields, "remove_object", %{"id" => id}, _project, :end, %{
         isError: false
       })
       when is_binary(id),
       do: Map.put(fields, :removed, [id])

  defp attach_scene_patch(fields, _name, _args, _project, _stage, _result), do: fields

  defp feed_project(project, feed) do
    case feed do
      id when is_binary(id) and id not in ["", "null", "main"] ->
        case Drafts.project(project, id) do
          {:ok, draft} -> draft
          _ -> nil
        end

      _ ->
        project
    end
  end

  defp feed_context(project, feed) do
    case feed do
      id when is_binary(id) and id not in ["", "null", "main"] ->
        case Drafts.project(project, id) do
          {:ok, draft} -> studio_context(draft)
          _ -> nil
        end

      _ ->
        studio_context(project)
    end
  end

  # A copy starts a render, which starts a new generation. The fact that
  # follows the tool belongs to the generation its feed is on by then.
  defp current_generation(%{turn_id: turn} = context, %{turn_id: turn, generation: generation}),
    do: %{context | generation: generation}

  defp current_generation(context, _current), do: context

  @doc "Whether a tool's returned pictures belong in the drafting area."
  def records?(name), do: name not in @unrecorded

  @doc "Records a local turn's image blocks before returning its unchanged MCP result."
  def took(result, name, args, project, actor) do
    plain = Map.drop(result, [:check, :options, :copy_summary, :copy_warning, :sheet])

    owner_actor? =
      match?(%LocalActor{}, actor) or
        (match?(%Clay.Accounts.Scope{}, actor) and Clay.Hosted.owner_mode?())

    if owner_actor? and records?(name) and not result.isError do
      try do
        pictures =
          result.content
          |> Enum.with_index()
          |> Enum.flat_map(fn
            {%{type: "image", data: data}, index} ->
              [save_picture(project, Base.decode64!(data), index)]

            _ ->
              []
          end)

        check = result[:check]
        options = result[:options]
        copy_summary = result[:copy_summary]
        copy_warning = result[:copy_warning]
        area = if DraftCalls.area_tool?(name), do: area_fields(project, args["draft"]), else: %{}

        if pictures != [] or not is_nil(check) or not is_nil(options) or is_binary(copy_summary) or
             is_binary(copy_warning) do
          fields = %{
            source: name,
            summary: Clay.Agent.Backend.tool_summary(args),
            pictures: pictures
          }

          fields = Map.merge(fields, area)
          fields = if check, do: Map.put(fields, :check, check), else: fields
          fields = if options, do: Map.put(fields, :options, options), else: fields
          fields = if copy_summary, do: Map.put(fields, :copy_summary, copy_summary), else: fields
          fields = if copy_warning, do: Map.put(fields, :copy_warning, copy_warning), else: fields
          Chat.append(project, :pad_item, fields)
          kind = if name == "draw_sheet", do: :sheet, else: :check

          if name == "draw_sheet" or check do
            target =
              case args["draft"] do
                nil ->
                  project

                id ->
                  case Drafts.project(project, id) do
                    {:ok, draft} -> draft
                    _ -> project
                  end
              end

            cue =
              %{pictures: pictures, check: check}
              |> Map.merge(result[:sheet] || %{})
              |> then(fn map ->
                if is_binary(args["title"]) and args["title"] != "",
                  do: Map.put(map, :title, String.slice(args["title"], 0, 80)),
                  else: map
              end)

            studio_emit(studio_context(target), kind, [], cue)
          end

          prune(project)
        end

        if area != %{} and pictures != [], do: kept(plain, pictures), else: plain
      rescue
        error ->
          Logger.warning("Could not record working picture: #{Exception.message(error)}")
          plain
      end
    else
      plain
    end
  end

  @doc "The chat's draft labels, only after the id resolves to an open draft."
  def area_fields(_project, id) when id in [nil, "", "null"], do: %{}

  def area_fields(project, id) do
    case Drafts.get(project, id) do
      {:ok, meta} -> %{area_id: meta["id"], area_name: meta["name"]}
      _ -> %{}
    end
  end

  defp kept(result, pictures) do
    lines = Enum.map_join(pictures, "\n", &("Kept: " <> &1))

    case result.content do
      [%{type: "text", text: text} = first | rest] ->
        %{result | content: [%{first | text: text <> "\n" <> lines} | rest]}

      blocks ->
        %{result | content: [%{type: "text", text: lines} | blocks]}
    end
  end

  @doc "Writes the bytes atomically. A unique suffix keeps parallel tool calls apart."
  def save_picture(project, bytes, index) do
    case save_picture(project, bytes, index, ".png") do
      {:ok, rel} -> rel
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp save_picture(project, bytes, index, ext) do
    name =
      "#{System.os_time(:millisecond)}_#{System.unique_integer([:positive])}_#{index}#{ext}"

    rel = Path.join(@path, name)

    with {:ok, dest} <- Projects.safe_path(project, rel) do
      File.mkdir_p!(Path.dirname(dest))
      tmp = dest <> ".tmp"

      try do
        File.write!(tmp, bytes, [:raw])
        File.rename!(tmp, dest)
      after
        File.rm(tmp)
      end

      {:ok, rel}
    else
      :error -> {:error, "#{@path} must be a folder inside the project."}
    end
  end

  @doc "Copies a project picture into the workpad, preserving its format."
  def copy_picture(project, rel) when is_binary(rel) do
    with {:ok, source} <- Projects.safe_path(project, rel),
         true <- File.regular?(source, [:raw]),
         ext when ext in ~w(.png .jpg .jpeg .webp) <- String.downcase(Path.extname(source)),
         {:ok, bytes} <- :file.read_file(source, [:raw]) do
      save_picture(project, bytes, 0, ext)
    else
      _ -> {:error, "Choose a picture in this project (.png, .jpg, .jpeg or .webp)."}
    end
  rescue
    error in [File.Error, File.RenameError] ->
      {:error, "Could not keep the picture: #{Exception.message(error)}"}
  end

  def copy_picture(_project, _rel),
    do: {:error, "Choose a picture in this project (.png, .jpg, .jpeg or .webp)."}

  @doc "Keeps the newest 1000 recorded pictures, ignoring files with unrelated names."
  def prune(project) do
    with {:ok, directory} <- Projects.safe_path(project, @path),
         {:ok, files} <- File.ls(directory) do
      files
      |> Enum.flat_map(fn file ->
        case Regex.run(~r/\A(\d+)_(\d+)_\d+\.(?:png|jpg|jpeg|webp)\z/, file,
               capture: :all_but_first
             ) do
          [ms, unique] -> [{String.to_integer(ms), String.to_integer(unique), file}]
          _ -> []
        end
      end)
      |> Enum.sort(:desc)
      |> Enum.drop(1000)
      |> Enum.each(fn {_, _, file} ->
        case File.rm(Path.join(directory, file)) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> prune_warning(:file.format_error(reason))
        end
      end)
    else
      {:error, :enoent} -> :ok
      {:error, reason} -> prune_warning(:file.format_error(reason))
      :error -> prune_warning("the workpad must be a directory inside the project")
    end
  end

  defp prune_warning(reason), do: Logger.warning("Could not prune working pictures: #{reason}")

  def fit_check([], _proud), do: nil

  def fit_check(pairs, proud) do
    collisions = Enum.count(pairs, &(&1["status"] == "interferes"))
    tight = Enum.count(pairs, &(&1["status"] == "tight"))
    standing = length(proud)

    badge(
      cond do
        collisions > 0 -> "fail"
        tight + standing > 0 -> "warn"
        true -> "pass"
      end,
      counts(
        [{collisions, "collision"}, {tight, "tight fit"}, {standing, "standing proud"}],
        "All clear"
      )
    )
  end

  def assembly_check(report) do
    issues = report["issues"] || []
    errors = Enum.count(issues, &(&1["severity"] == "error"))
    warnings = Enum.count(issues, &(&1["severity"] == "warning"))

    badge(
      cond do
        errors > 0 -> "fail"
        warnings > 0 -> "warn"
        true -> "pass"
      end,
      counts([{errors, "error"}, {warnings, "warning"}], "All clear")
    )
  end

  def print_check(result) do
    case length(result["issues"] || []) do
      0 ->
        label =
          if result["rotate"] && result["rotate"] != [0, 0, 0],
            do: "Prints in checked pose",
            else: "Prints as it is"

        badge("pass", label)

      n ->
        badge("warn", "#{n} print #{if n == 1, do: "issue", else: "issues"}")
    end
  end

  defp badge(tone, label), do: %{"tone" => tone, "label" => label}

  defp counts(rows, clear) do
    labels =
      for {n, label} <- rows, n > 0 do
        "#{n} #{label}#{if n != 1 and label != "standing proud", do: "s", else: ""}"
      end

    case labels do
      [] -> clear
      labels -> Enum.join(labels, ", ")
    end
  end
end
