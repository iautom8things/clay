defmodule Clay.Workpad.Drafts do
  @moduledoc "Separate project folders for local drafts. Metadata never stores an absolute path."

  alias Clay.{Project, Projects, Scene}
  alias Clay.Assembly.Sources
  alias Clay.Scene.Object
  alias Clay.Workpad.Drafts.Copy

  @id ~r/\A[a-z0-9][a-z0-9-]{0,39}\z/
  @root ".clay/drafts"
  # The file discard/2 writes before it removes a draft, named @marker <> id.
  @marker ".discarded-"
  @max_open 50
  @no_links "Draft files must stay inside the project, without symlinks."

  @doc "How many drafts may be open at once; more only happens when something loops."
  def max_open, do: @max_open

  @doc """
  Opens an empty draft. Objects and frozen context can be pulled into it. When a render
  holds them past `Copy.render_wait/0`, no draft is left and the error says to try again.
  `turn:` is the agent turn that asked (`Clay.Agent.turn/1`).
  """
  def open(project, name, opts \\ []) do
    with {:ok, name} <- clean_name(name) do
      :global.trans({{__MODULE__, project.dir}, self()}, fn ->
        existing = list(project)

        cond do
          Enum.any?(existing, &(String.downcase(&1["name"]) == String.downcase(name))) ->
            {:error, "A draft named #{name} is already open. Reuse it or choose another name."}

          length(existing) >= (limit = Keyword.get(opts, :max_open, @max_open)) ->
            {:error,
             "#{limit} drafts are open, which only happens when something loops. Discard the ones you're done with, or ask the person."}

          true ->
            create(project, name, opts)
        end
      end)
    end
  rescue
    e in [File.Error, File.CopyError, File.RenameError] ->
      {:error, "Could not open the draft: #{Exception.message(e)}"}
  end

  @doc """
  Readable open drafts, newest first. Incomplete or unsafe folders are skipped, and
  so is a draft `discard/2` reserved, while its files are still going.
  """
  def list(project) do
    with {:ok, root} <- safe(project, @root), {:ok, names} <- File.ls(root) do
      reserved = reserved(root, names)

      for id <- names,
          not MapSet.member?(reserved, id),
          {:ok, meta} <- [get(project, id)],
          do: latest_metadata(project, meta)
    else
      _ -> []
    end
    |> Enum.sort_by(&{&1["at"] || "", &1["id"]}, :desc)
  end

  @doc """
  The working draft as `{meta, viewer_manifest}`: the newest open draft with
  something to show, or nil for Main. A draft opened and not rendered yet has
  nothing, so the draft before it stays. A draft whose scene doesn't read means
  Main. A contender's stage tile draws this draft over its Main, and a
  contender's ended turn copies it into Main (`Clay.Proposals`).
  """
  def working(project) do
    project
    |> list()
    |> Enum.find_value(fn %{"id" => id} = meta ->
      case viewer_manifest(project, id) do
        %{} = manifest -> {meta, manifest}
        nil -> if unreadable?(project, id), do: :main
      end
    end)
    |> case do
      {_meta, _manifest} = shown -> shown
      _main -> nil
    end
  end

  defp unreadable?(project, id) do
    case project(project, id) do
      {:ok, draft} -> match?({:error, _}, read_scene(draft))
      _ -> false
    end
  end

  # Only edits count. A render rewrites .clay/out/scene.json even on a cache hit,
  # writes .scad files under .clay/out and .clay/clay.scad, and a Take preview
  # or a copy renders its source.
  defp latest_metadata(project, meta) do
    target = project(project, meta)

    times =
      for rel <- regular_files(target, "."),
          edited?(rel),
          {:ok, file} <- [Projects.safe_path(target, rel)],
          {:ok, stat} <- [File.stat(file, [:raw, time: :posix])],
          do: stat.mtime

    # An mtime has whole seconds, so it shows a later change only once it is
    # more than a second past "at". Opening writes the scene just after "at".
    with newest when is_integer(newest) <- Enum.max(times, fn -> nil end),
         {:ok, at, _} <- DateTime.from_iso8601(meta["at"] || ""),
         {:ok, changed} <- DateTime.from_unix(newest),
         true <- DateTime.diff(changed, at, :microsecond) > 1_000_000 do
      Map.put(meta, "at", DateTime.to_iso8601(changed))
    else
      _ -> meta
    end
  end

  defp edited?(".clay/scene.json"), do: true
  defp edited?(".clay/clay.scad"), do: false

  defp edited?(rel),
    do: Path.extname(rel) == ".scad" and not String.starts_with?(rel, ".clay/out/")

  @doc "Validates an id and its metadata before returning it."
  def get(project, id) do
    with true <- valid_id?(id),
         {:ok, file} <- safe(project, "#{@root}/#{id}/.clay/draft.json"),
         {:ok, bytes} <- :file.read_file(file, [:raw]),
         {:ok, %{"id" => ^id, "name" => name} = meta} <- Jason.decode(bytes),
         {:ok, ^name} <- clean_name(name),
         at when is_binary(at) <- meta["at"],
         {:ok, _, _} <- DateTime.from_iso8601(at),
         true <- Enum.all?(~w(pulled context clean), &is_map(Map.get(meta, &1, %{}))) do
      {:ok, meta}
    else
      _ -> {:error, "No open draft #{inspect(id)}. Use list_drafts to see open drafts."}
    end
  end

  @doc "A draft project has its own paths, cache keys, locks and broadcast topic."
  def project(project, %{"id" => id} = meta) do
    %{
      project
      | id: nil,
        dir: Path.join([project.dir, @root, id]),
        slug: project.slug <> "__draft_" <> id,
        title: meta["name"],
        main: nil,
        area: %{id: id, of: Clay.Project.key(project)}
    }
  end

  def project(project, id) do
    with {:ok, meta} <- get(project, id), do: {:ok, project(project, meta)}
  end

  @doc "Copies printable inputs before rendering, outside the draft sweep."
  def print_snapshot(parent, source) do
    with {:ok, root} <- Projects.safe_path(parent, ".clay/out/drafts"),
         {:ok, _} <- read_scene(source) do
      folder = Path.join(root, ".source-#{Ecto.UUID.generate()}")
      snapshot = %{source | id: nil, area: nil, dir: folder}
      File.mkdir_p!(folder)

      try do
        fingerprint = Clay.History.fingerprint(source)
        inputs = main_files(source)

        for rel <- regular_files(source, "."),
            not String.starts_with?(rel, [".clay/out/", ".clay/history/", "export/"]) or
              rel in inputs do
          {:ok, from} = Projects.safe_path(source, rel)
          target = Path.join(folder, rel)
          File.mkdir_p!(Path.dirname(target))
          File.cp!(from, target)
        end

        if fingerprint == Clay.History.fingerprint(source) do
          {:ok, snapshot}
        else
          File.rm_rf(folder)
          {:error, "Print inputs changed while snapshotting. Retry this source."}
        end
      rescue
        e ->
          File.rm_rf(folder)
          {:error, "Could not snapshot print inputs: #{Exception.message(e)}"}
      end
    end
  end

  @doc """
  Deletes a validated draft's files and reserves its id, leaving saved chat pictures alone.
  Waits `Copy.render_wait/0` for the draft's render, then answers `Copy.busy/0` and keeps it.
  """
  def discard(project, id) do
    with {:ok, meta} <- get(project, id) do
      remove = fn ->
        with {:ok, _} <- get(project, id),
             :ok <- reserve_id(project, id),
             {:ok, _} <- remove_draft_path(project, id) do
          Clay.Chat.broadcast(Clay.Project.key(project), {:areas, :changed})
          # A comparison's stage draws this draft: its parent's page rereads the feeds.
          Clay.Proposals.progress(project, :drafts, id)
          :ok
        end
      end

      case Clay.Assembly.while_idle(project(project, meta), remove, Copy.render_wait()) do
        {:error, :render_busy} -> {:error, Copy.busy()}
        result -> result
      end
    end
  end

  @doc """
  Ids `discard/2` reserved, sorted. Each names a draft that is gone or still
  being removed, and the id never names an open draft again.
  """
  def discarded(project) do
    with {:ok, root} <- safe(project, @root), {:ok, names} <- File.ls(root) do
      root |> reserved(names) |> Enum.sort()
    else
      _ -> []
    end
  end

  @doc "Whether `id` names an open draft: it reads, and `discard/2` has not reserved it."
  def open?(project, id) do
    with {:ok, _} <- get(project, id), {:ok, root} <- safe(project, @root) do
      not marker?(root, id)
    else
      _ -> false
    end
  end

  defp reserved(root, names),
    do: for(@marker <> id <- names, marker?(root, id), into: MapSet.new(), do: id)

  # A reservation is the regular file reserve_id/2 writes. Any other entry by
  # that name is one discard/2 refused.
  defp marker?(root, id) do
    valid_id?(id) and
      match?({:ok, %{type: :regular}}, File.lstat(Path.join(root, @marker <> id), [:raw]))
  end

  @doc "Reads a draft scene without allowing a malformed object to stop a turn or page."
  def read_scene(project) do
    case Scene.read(project) do
      {:ok, scene} ->
        {:ok, scene}

      {:error, message} ->
        {:error, "This draft won't load: #{message}. Fix its scene or discard_draft."}
    end
  rescue
    error ->
      {:error,
       "This draft won't load: #{Exception.message(error)}. Fix its scene or discard_draft."}
  end

  @doc "A rendered draft has a manifest, including an empty scene or a render error."
  def rendered?(project, id) do
    with {:ok, draft} <- project(project, id),
         {:ok, %{type: :regular}} <- File.stat(Clay.Assembly.manifest_path(draft), [:raw]) do
      true
    else
      _ -> false
    end
  end

  @doc "Rebases every manifest URL onto the real project's authenticated file route."
  def viewer_manifest(project, id) do
    with {:ok, draft} <- project(project, id),
         {:ok, _scene} <- read_scene(draft),
         %{} = manifest <- Clay.Assembly.manifest(draft) do
      map_urls(manifest, project, id)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp map_urls(value, project, id) when is_map(value) do
    Map.new(value, fn
      {"url", url} when is_binary(url) -> {"url", area_url(project, id, url)}
      {key, child} -> {key, map_urls(child, project, id)}
    end)
  end

  defp map_urls(value, project, id) when is_list(value),
    do: Enum.map(value, &map_urls(&1, project, id))

  defp map_urls(value, _project, _id), do: value

  defp area_url(project, id, url) do
    case Regex.run(~r{\A/(?:files|project-assets)/([^/]+)/([^?]+)\?v=(.*)\z}, url) do
      [_, owner, rel, version] ->
        relative = URI.decode(rel)
        prefix = ".clay/drafts/#{id}/"

        relative =
          if owner == Clay.Project.key(project) and String.starts_with?(relative, prefix),
            do: relative,
            else: prefix <> relative

        Clay.Downloads.fetch_url(
          project,
          relative,
          URI.decode_www_form(version)
        )

      _ ->
        url
    end
  end

  @doc "Whether an untrusted value can name a draft folder."
  def valid_id?(id), do: is_binary(id) and id not in ["main", "null"] and Regex.match?(@id, id)

  @doc "Refreshes shared inputs without symlinks or write-through .scad files."
  def refresh_links(project, meta) do
    target = project(project, meta)

    with {:ok, _} <- get(project, meta["id"]) do
      roots = ~w(.clay/media .clay/frames .clay/traces)
      files = Enum.flat_map(roots, &regular_files(project, &1))

      names =
        case File.ls(Project.clay_dir(project)) do
          {:ok, names} -> names
          _ -> []
        end

      shared =
        for name <- names,
            String.starts_with?(name, ["reference.", "analysis"]),
            rel = Path.join(".clay", name),
            {:ok, file} <- [Projects.safe_path(project, rel)],
            File.regular?(file, [:raw]),
            do: rel

      Enum.reduce_while(files ++ shared, :ok, fn rel, :ok ->
        case refresh_input(project, target, rel) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc "Brings named project inputs into a draft, copying every .scad and its dependencies."
  def bring_named(project, meta, args) do
    target = project(project, meta)

    with :ok <- draft_paths(target),
         :ok <- input_paths(target, args),
         {:ok, scene} <- read_scene(target),
         :ok <- input_paths(target, Enum.map(scene.objects, & &1.source)) do
      args
      |> strings()
      |> Enum.uniq()
      |> Enum.reduce_while(:ok, fn value, :ok ->
        cond do
          String.starts_with?(value, [".clay/drafts/", ".clay/proposals/"]) ->
            {:halt,
             {:error, "Name an input in the project or this draft, not another draft: #{value}."}}

          File.regular?(Path.expand(value, project.dir), [:raw]) ->
            case bring_file(project, target, value, MapSet.new()) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end

          true ->
            {:cont, :ok}
        end
      end)
    end
  end

  @doc "A detailed snapshot for refusing a replace after the original object changes."
  def object_hash(project, scene, id, opts \\ []) do
    case Scene.get(scene, id) do
      nil ->
        nil

      object ->
        {objects, inputs} =
          case Clay.Workpad.Drafts.Copy.plan(project, [id], Keyword.put_new(opts, :owned, true)) do
            {:ok, plan} ->
              {plan.objects, plan.files}

            {:error, _} ->
              objects = hash_family(scene, MapSet.new([id]))
              files = objects |> Enum.flat_map(&object_files(project, &1)) |> Enum.uniq()

              inputs =
                Map.new(files, fn rel ->
                  bytes =
                    with {:ok, file} <- Projects.safe_path(project, rel),
                         {:ok, bytes} <- :file.read_file(file, [:raw]),
                         do: bytes

                  {rel, bytes}
                end)

              {objects, inputs}
          end

        family = Enum.reject(objects, &(&1.id == id))
        fields = object |> Object.to_map() |> Map.delete("visible")
        field_hashes = Map.new(fields, fn {key, value} -> {key, hash(value)} end)
        ids = Enum.map(objects, & &1.id)
        joints = Enum.filter(scene.joints, &(&1["a"] in ids or &1["b"] in ids))

        field_hashes =
          if joints == [],
            do: field_hashes,
            else: Map.put(field_hashes, "joints", hash(Enum.sort_by(joints, & &1["id"])))

        family_hashes = Map.new(family, &{&1.id, hash(Map.delete(Object.to_map(&1), "visible"))})

        file_hashes =
          Map.new(inputs, fn {file, bytes} ->
            rel =
              case Projects.relative_path(project, file) do
                {:ok, rel} -> rel
                _ -> file
              end

            {rel, if(is_binary(bytes), do: hash(bytes), else: "missing")}
          end)

        snapshot = %{"fields" => field_hashes, "family" => family_hashes, "files" => file_hashes}

        Map.merge(snapshot, %{
          "hash" => hash(snapshot),
          "owned" => Keyword.get(opts, :owned, true)
        })
    end
  end

  @doc "Object ids and their hashes, for the copy interference log."
  def object_hashes(project) do
    scene = Scene.load(project)

    Map.new(scene.objects, fn object ->
      snapshot = object_hash(project, scene, object.id, owned: true)
      inputs = snapshot |> Map.delete("hash") |> update_in(["fields"], &Map.delete(&1, "joints"))
      {object.id, hash(inputs)}
    end)
  end

  @doc "Authored-input hashes including joints, independent of render output."
  def work_hashes(project) do
    case read_scene(project) do
      {:ok, scene} ->
        Map.new(scene.objects, fn object ->
          {object.id, object_hash(project, scene, object.id, owned: true)["hash"]}
        end)

      {:error, _} ->
        %{}
    end
  end

  @doc "Main's root SCAD files, scene, object sources, project includes and literal imports, relative to the project."
  def main_files(project) do
    roots =
      project.dir
      |> Path.join("*.scad")
      |> Path.wildcard()
      |> Enum.map(&Path.relative_to(&1, project.dir))

    sources =
      for object <- Scene.load(project).objects,
          file <- main_source_files(project, object),
          is_binary(file),
          {:ok, safe} <- [Projects.safe_path(project, file)],
          rel = relative!(project, safe),
          rel != ".clay/clay.scad",
          not private_input?(rel),
          do: rel

    Enum.sort(Enum.uniq([".clay/scene.json" | roots ++ sources]))
  end

  defp private_input?(rel),
    do:
      Enum.any?(
        ~w(.clay/drafts .clay/proposals .clay/history),
        &(rel == &1 or String.starts_with?(rel, &1 <> "/"))
      )

  defp main_source_files(project, object) do
    rel = object.source["file"]

    includes =
      if is_binary(rel) and Path.extname(rel) == ".scad" do
        deps = Sources.deps(Path.expand(rel, project.dir), Project.path(project, "clay.scad"))

        includes =
          for {file, text} <- deps,
              [_, inc] <- Regex.scan(~r/^\s*(?:include|use)\s*<([^>]+)>/m, text),
              not Clay.Workpad.Drafts.Copy.library_reference?(project, file, inc),
              do: Path.expand(inc, Path.dirname(file))

        imports =
          for {file, _size, _mtime} <- Sources.imports(deps, project.dir),
              File.regular?(file, [:raw]),
              do: file

        includes ++ imports
      else
        []
      end

    [rel | object_files(project, object)] ++ includes
  end

  @doc "Content hashes of main's files. Missing files stay in the snapshot."
  def main_hashes(project) do
    Map.new(main_files(project), fn rel ->
      digest =
        with {:ok, file} <- Projects.safe_path(project, rel),
             {:ok, bytes} <- :file.read_file(file, [:raw]),
             do: file_hash(rel, bytes)

      {rel, if(is_binary(digest), do: digest, else: "missing")}
    end)
  end

  @doc "Saves the turn baseline, or advances only the supplied files after a copy."
  def save_main(project, files \\ :all, reused \\ %{}) do
    with false <- Clay.Hosted.enabled?(),
         {:ok, file} <- safe(project, "#{@root}/main.json") do
      hashes =
        if files == :all do
          main_hashes(project)
        else
          before =
            with {:ok, bytes} <- :file.read_file(file, [:raw]),
                 {:ok, %{} = saved} <- Jason.decode(bytes),
                 do: saved,
                 else: (_ -> %{})

          before =
            Enum.reduce(reused, before, fn {rel, bytes}, acc ->
              # A reused input keeps any earlier baseline because the copy did not write it.
              Map.put_new(acc, rel, file_hash(rel, bytes))
            end)

          Map.merge(before, Map.new(files, fn {rel, bytes} -> {rel, file_hash(rel, bytes)} end))
        end

      tmp = file <> ".#{System.unique_integer([:positive])}.tmp"

      try do
        with :ok <- File.mkdir_p(Path.dirname(file)),
             :ok <- File.write(tmp, Jason.encode!(hashes), [:raw]),
             do: File.rename(tmp, file)
      after
        File.rm(tmp)
      end
    else
      true -> :ok
      error -> error
    end
  end

  defp file_hash(".clay/scene.json", bytes), do: hash(Scene.hash_input(bytes))
  defp file_hash(_rel, bytes), do: hash(bytes)

  @doc "Marks a draft as used during this turn."
  def touch(project, %{"id" => id}) do
    with {:ok, draft} <- project(project, id) do
      Scene.locked(draft, fn ->
        with {:ok, meta} <- get(project, id),
             {:ok, file} <- safe(project, "#{@root}/#{id}/.clay/draft.json") do
          tmp = file <> ".#{System.unique_integer([:positive])}.tmp"

          try do
            with :ok <-
                   File.write(
                     tmp,
                     Jason.encode!(
                       Map.put(meta, "touched", DateTime.to_iso8601(DateTime.utc_now()))
                     ),
                     [:raw]
                   ),
                 do: File.rename(tmp, file)
          after
            File.rm(tmp)
          end
        end
      end)
    end
  end

  @doc "Keeps draft object hashes from the beginning of a local user turn, across follow-ups."
  def save_turn(project, %DateTime{} = since) do
    unless Clay.Hosted.enabled?() do
      key = DateTime.to_iso8601(since)

      with {:ok, file} <- safe(project, "#{@root}/turn.json") do
        unless turn_snapshot(project)["since"] == key do
          drafts = Map.new(list(project), &{&1["id"], work_hashes(project(project, &1))})
          tmp = file <> ".#{System.unique_integer([:positive])}.tmp"

          try do
            with :ok <- File.mkdir_p(Path.dirname(file)),
                 :ok <-
                   File.write(tmp, Jason.encode!(%{"since" => key, "drafts" => drafts}), [:raw]),
                 do: File.rename(tmp, file)
          after
            File.rm(tmp)
          end
        end
      end
    end
  end

  defp turn_snapshot(project) do
    with {:ok, file} <- safe(project, "#{@root}/turn.json"),
         {:ok, bytes} <- :file.read_file(file, [:raw]),
         {:ok, %{"drafts" => drafts} = snapshot} when is_map(drafts) <- Jason.decode(bytes),
         do: snapshot,
         else: (_ -> %{})
  end

  @doc "Drafts changed since `since` that still hold changed or new non-context objects."
  def uncopied(project, since) do
    snapshot = turn_snapshot(project)

    before =
      if match?(%DateTime{}, since) and snapshot["since"] == DateTime.to_iso8601(since),
        do: snapshot["drafts"] || %{},
        else: %{}

    for listed <- list(project),
        {:ok, meta} <- [get(project, listed["id"])],
        draft = project(project, meta),
        {:ok, scene} <- [read_scene(draft)],
        now = work_hashes(draft),
        touched_since?(meta["touched"], since) or touched_since?(meta["at"], since) or
          (Map.has_key?(before, meta["id"]) and before[meta["id"]] != now),
        clean = meta["clean"] || %{},
        context = meta["context"] || %{},
        objects =
          for(
            object <- scene.objects,
            object.role not in ~w(reference source context) and
              not Map.has_key?(context, object.id),
            now[object.id] != clean[object.id],
            not Map.has_key?(before, meta["id"]) or
              get_in(before, [meta["id"], object.id]) != now[object.id],
            do: object.id
          ),
        objects != [],
        do: Map.put(meta, "objects", objects)
  end

  defp touched_since?(_at, nil), do: true

  defp touched_since?(at, %DateTime{} = since) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> DateTime.compare(at, since) != :lt
      _ -> false
    end
  end

  defp touched_since?(_at, _since), do: false

  @doc "Pulled objects whose original source changed, including another open draft."
  def origin_changes(project, meta) do
    for {id, snapshot} <- Map.merge(meta["pulled"] || %{}, meta["context"] || %{}),
        is_map(snapshot),
        from = snapshot["from"],
        from == "main" or valid_id?(from),
        origin = if(from == "main", do: {:ok, project}, else: project(project, from)),
        changed_origin?(origin, id, snapshot),
        into: %{},
        do: {id, from}
  end

  defp changed_origin?(origin, id, snapshot) do
    current = origin_hash(origin, id)

    cond do
      is_nil(current) ->
        not (snapshot["from"] == "main" and snapshot["added"] == true)

      current["hash"] == snapshot["hash"] ->
        false

      snapshot["from"] == "main" and current["hash"] in List.wrap(snapshot["prior"]) ->
        false

      snapshot["owned"] != true ->
        legacy = origin_hash(origin, id, owned: false)
        is_nil(legacy) or legacy["hash"] != snapshot["hash"]

      true ->
        true
    end
  end

  defp origin_hash(origin, id, opts \\ [])

  defp origin_hash({:ok, source}, id, opts) do
    case read_scene(source) do
      {:ok, scene} -> object_hash(source, scene, id, opts)
      {:error, _} -> nil
    end
  rescue
    _ -> nil
  end

  defp origin_hash(_origin, _id, _opts), do: nil

  @doc "A bounded reminder of readable drafts, with no line when none are open."
  def reminder_line(project) do
    drafts = list(project)

    main_ids =
      case read_scene(project) do
        {:ok, scene} -> MapSet.new(scene.objects, & &1.id)
        {:error, _} -> MapSet.new()
      end

    lines =
      for meta <- Enum.take(drafts, 12) do
        changes = origin_changes(project, meta)

        contents =
          case read_scene(project(project, meta)) do
            {:ok, scene} ->
              objects =
                scene.objects
                |> Enum.reject(&(&1.id == "reference"))
                |> Enum.map_join(", ", fn object ->
                  case changes[object.id] do
                    nil -> object.id
                    from -> object.id <> " (moved in #{from})"
                  end
                end)

              removed =
                for {id, %{"from" => "main"}} <- meta["pulled"] || %{},
                    MapSet.member?(main_ids, id),
                    is_nil(Scene.get(scene, id)),
                    do: id

              warning =
                if removed == [],
                  do: "",
                  else:
                    "; Main still has #{Enum.join(removed, ", ")}. To take it out of the design, use copy_objects with remove: #{inspect(removed)}"

              if(objects == "", do: "empty", else: objects) <> warning

            {:error, message} ->
              message
          end

        moved =
          for {id, "main"} <- changes, do: id

        warning =
          if moved == [], do: "", else: "; #{Enum.join(moved, ", ")} moved on main, pull again"

        ~s(#{meta["id"]} "#{meta["name"]}": #{if contents == "", do: "empty", else: contents}#{warning})
      end

    rest = max(length(drafts) - 12, 0)

    case lines do
      [] ->
        ""

      _ ->
        "Open drafts: " <>
          Enum.join(lines, "; ") <> if(rest > 0, do: "; and #{rest} more.", else: ".")
    end
  end

  @doc "Drops idle render output, then oldest output over the project budget. Sources stay."
  def sweep(project, opts \\ []) do
    keep = Keyword.get(opts, :current)

    budget =
      Keyword.get(
        opts,
        :budget,
        Application.get_env(:clay, :drafts_render_budget_bytes, 500_000_000)
      )

    now = System.os_time(:second)

    drafts = list(project)

    areas =
      for meta <- drafts,
          meta["id"] != keep,
          target = project(project, meta),
          {:ok, out} <- [Projects.safe_path(target, ".clay/out")],
          File.dir?(out, [:raw]) do
        files = regular_files(target, ".")

        times =
          for rel <- files,
              Path.extname(rel) == ".scad" or
                rel in [".clay/scene.json", ".clay/out/scene.json", ".clay/out/manifest.json"],
              {:ok, file} <- [Projects.safe_path(target, rel)],
              {:ok, st} <- [File.stat(file, [:raw, time: :posix])],
              do: st.mtime

        {Enum.max(times, fn -> now end), target}
      end

    for {mtime, target} <- areas, now - mtime > 86400, do: drop_output(project, target)
    areas = Enum.sort_by(areas, &elem(&1, 0))

    total =
      Enum.reduce(drafts, 0, fn meta, sum -> sum + output_size(project(project, meta)) end)

    Enum.reduce(areas, total, fn {_, target}, total ->
      with true <- total > budget,
           size = output_size(target),
           :dropped <- drop_output(project, target) do
        total - size
      else
        _ -> total
      end
    end)

    Clay.Chat.broadcast(Clay.Project.key(project), {:areas, :changed})
    :ok
  rescue
    _ -> :ok
  end

  # A draft that is rendering right now is in use, so the sweep leaves it for
  # next time instead of waiting: it runs inside open_draft and at turn start.
  defp drop_output(project, %{area: %{id: id}} = target) do
    case Clay.Assembly.while_idle(
           target,
           fn -> remove_draft_path(project, "#{id}/.clay/out") end,
           0
         ) do
      {:ok, _} -> :dropped
      _ -> :kept
    end
  end

  defp output_size(target) do
    Enum.reduce(regular_files(target, ".clay/out"), 0, fn rel, total ->
      with {:ok, file} <- Projects.safe_path(target, rel),
           {:ok, stat} <- File.stat(file, [:raw]) do
        total + stat.size
      else
        _ -> total
      end
    end)
  end

  defp hash_family(scene, ids) do
    expanded =
      Enum.reduce(scene.objects, ids, fn obj, acc ->
        if (obj.role in ["volume", "source", "hardware"] and MapSet.member?(ids, obj.parent)) or
             (obj.role == "source" and Enum.any?(ids, &(obj.id == &1 <> "_src"))) or
             (obj.role == "hardware" and
                Enum.any?(Map.keys(obj.holes || %{}), &MapSet.member?(ids, &1))) do
          MapSet.put(acc, obj.id)
        else
          acc
        end
      end)

    if expanded == ids,
      do: Enum.filter(scene.objects, &MapSet.member?(ids, &1.id)),
      else: hash_family(scene, expanded)
  end

  defp object_files(project, object) do
    case object.source do
      %{"file" => rel} when is_binary(rel) ->
        with {:ok, file} <- Projects.safe_path(project, rel) do
          if Path.extname(file) == ".scad" do
            deps = Sources.deps(file, Project.path(project, "clay.scad"))

            for {path, _} <- deps,
                {:ok, safe} <- [Projects.safe_path(project, path)],
                do: relative!(project, safe)
          else
            [rel]
          end
        else
          _ -> [rel]
        end

      _ ->
        []
    end
  end

  defp hash(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp draft_paths(target) do
    if Enum.all?(
         ~w(.clay/scene.json .clay/out .clay/clay.scad .clay/objects .clay/context),
         &match?({:ok, _}, Projects.safe_path(target, &1))
       ) do
      :ok
    else
      {:error, "Draft files must stay inside the draft, without symlinks."}
    end
  end

  defp input_paths(project, value) when is_map(value) do
    Enum.reduce_while(value, :ok, fn {key, value}, :ok ->
      result =
        if key in ["file", "outlines"] and is_binary(value) do
          case Projects.safe_path(project, value) do
            {:ok, _} ->
              :ok

            _ ->
              {:error, "Input #{inspect(value)} must stay inside this draft, without symlinks."}
          end
        else
          input_paths(project, value)
        end

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp input_paths(project, values) when is_list(values) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case input_paths(project, value) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp input_paths(_project, _value), do: :ok

  defp strings(value) when is_map(value),
    do: Enum.flat_map(value, fn {_, value} -> strings(value) end)

  defp strings(value) when is_list(value), do: Enum.flat_map(value, &strings/1)
  defp strings(value) when is_binary(value), do: [value]
  defp strings(_), do: []

  # Paths come back relative to the project, like ".clay/scene.json", never "./.clay/scene.json".
  defp regular_files(project, rel) do
    with {:ok, root} <- Projects.safe_path(project, "."),
         {:ok, file} <- Projects.safe_path(project, rel) do
      walk_files(root, if(file == root, do: "", else: Path.relative_to(file, root)))
    else
      _ -> []
    end
  end

  defp walk_files(root, rel) do
    file = Path.join(root, rel)

    case File.lstat(file, [:raw]) do
      {:ok, %{type: :regular}} ->
        [rel]

      {:ok, %{type: :directory}} ->
        case File.ls(file) do
          {:ok, names} -> Enum.flat_map(names, &walk_files(root, Path.join(rel, &1)))
          _ -> []
        end

      _ ->
        []
    end
  end

  defp refresh_input(project, target, rel) do
    with {:ok, from} <- safe(project, rel),
         {:ok, to} <- safe(target, rel),
         {:ok, source} <- File.stat(from, [:raw]) do
      case File.lstat(to, [:raw]) do
        {:ok, %{type: :regular, inode: inode}} ->
          if inode == source.inode or
               (String.downcase(Path.extname(rel)) != ".scad" and
                  :file.read_file(from, [:raw]) != :file.read_file(to, [:raw])),
             do: File.rm(to)

        _ ->
          :ok
      end

      bring_file(project, target, rel, MapSet.new())
    end
  end

  defp bring_file(project, target, rel, seen) do
    with {:ok, from} <- safe(project, rel),
         {:ok, rel} <- Projects.relative_path(project, from),
         false <- private_input?(rel),
         {:ok, to} <- safe(target, rel),
         {:ok, %{type: :regular, inode: inode}} <- File.lstat(from, [:raw]) do
      cond do
        MapSet.member?(seen, rel) ->
          :ok

        match?({:ok, %{inode: ^inode}}, File.stat(to, [:raw])) ->
          File.rm!(to)
          bring_file(project, target, rel, seen)

        File.exists?(to, [:raw]) ->
          :ok

        true ->
          File.mkdir_p!(Path.dirname(to))
          scad? = String.downcase(Path.extname(from)) == ".scad"

          if scad? or String.starts_with?(rel, ".clay/objects/"),
            do: File.cp!(from, to),
            else: clone_file!(from, to)

          if scad? do
            deps = Sources.deps(from, Project.path(project, "clay.scad"))

            Enum.reduce_while(deps, :ok, fn {file, _}, :ok ->
              case bring_file(project, target, file, MapSet.put(seen, rel)) do
                :ok -> {:cont, :ok}
                error -> {:halt, error}
              end
            end)
          else
            sibling = Path.rootname(rel) <> ".glb"

            if sibling != rel and File.regular?(Path.join(project.dir, sibling), [:raw]),
              do: bring_file(project, target, sibling, MapSet.put(seen, rel)),
              else: :ok
          end
      end
    else
      _ ->
        {:error,
         "Input #{inspect(rel)} must be a regular file inside the project, without symlinks."}
    end
  rescue
    e in [File.Error, File.CopyError] ->
      {:error, "Could not bring input #{inspect(rel)}: #{Exception.message(e)}"}
  end

  defp clone_file!(from, to) do
    case System.cmd("cp", ["-c", "--", from, to], stderr_to_stdout: true) do
      {_, 0} -> :ok
      _ -> File.cp!(from, to)
    end
  rescue
    _ -> File.cp!(from, to)
  end

  defp clean_name(name) when is_binary(name) do
    if String.valid?(name) do
      cleaned = String.trim(name)

      cond do
        not String.match?(cleaned, ~r/[\p{L}\p{N}]/u) ->
          {:error, "Give the draft a name with letters or digits."}

        String.length(cleaned) > 40 ->
          {:error, "Keep the draft name to at most 40 characters."}

        String.downcase(cleaned) == "main" ->
          {:error, "Main is the design, so choose another draft name."}

        true ->
          {:ok, cleaned}
      end
    else
      {:error, "Give the draft a readable name."}
    end
  end

  defp clean_name(_), do: {:error, "Give the draft a name as text."}

  defp create(project, name, opts) do
    sweep(project)

    with {:ok, root} <- safe(project, @root) do
      File.mkdir_p!(root)

      for entry <- File.ls!(root),
          String.starts_with?(entry, ".tmp-"),
          do: remove_draft_path(project, entry)

      stem = name |> Projects.slugify() |> String.replace("_", "-") |> String.slice(0, 40)
      stem = if stem in ["", "main", "null"], do: "draft", else: stem
      id = available_id(root, stem, 1)
      tmp = ".tmp-#{System.unique_integer([:positive])}"

      meta = %{
        "id" => id,
        "name" => name,
        "at" => DateTime.to_iso8601(DateTime.utc_now()),
        "pulled" => %{},
        "context" => %{},
        "clean" => %{}
      }

      try do
        with :ok <- place(project, tmp, id, meta) do
          case refresh_links(project, meta) do
            :ok ->
              result = pull_open(project, meta, opts)
              Clay.Chat.broadcast(Clay.Project.key(project), {:areas, :changed})
              result

            error ->
              remove_draft_path(project, id)
              error
          end
        end
      after
        remove_draft_path(project, tmp)
      end
    end
  end

  # Writes the new draft in a temporary folder and renames it into place,
  # resolving both folders again just before each step. Renaming a folder
  # onto a symlink fails, so a link made at the draft's path after the check
  # gets nothing.
  defp place(project, tmp, id, meta) do
    with {:ok, staging} <- safe(project, Path.join(@root, tmp)),
         :ok <- write_empty(staging, meta),
         {:ok, staging} <- safe(project, Path.join(@root, tmp)),
         {:ok, dir} <- safe(project, Path.join(@root, id)) do
      case File.rename(staging, dir) do
        :ok -> :ok
        {:error, :enotdir} -> {:error, @no_links}
        {:error, reason} -> {:error, "Could not open the draft: #{:file.format_error(reason)}"}
      end
    end
  end

  # Rebuilds a draft whose folder was just deleted. Writing at the old path
  # would follow a link made there since.
  defp replace_empty(project, id, meta) do
    tmp = ".tmp-#{System.unique_integer([:positive])}"

    try do
      with :ok <- place(project, tmp, id, meta) do
        refresh_links(project, meta)
        :reset
      end
    after
      remove_draft_path(project, tmp)
    end
  end

  defp write_empty(dir, meta) do
    File.mkdir_p!(Path.join(dir, ".clay"))
    File.write!(Path.join(dir, ".clay/draft.json"), Jason.encode!(meta), [:raw])

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{version: 1, objects: []}),
      [:raw]
    )
  end

  defp pull_open(project, meta, opts) do
    objects = option(opts, :objects, [])
    context = option(opts, :context, [])
    turn = option(opts, :turn, nil)

    result =
      with :ok <- opening_names(objects),
           :ok <- opening_names(context),
           :ok <- opening_plan(project, objects, []),
           :ok <- opening_plan(project, context, as: "context"),
           {:ok, context_notices} <-
             opening_copy(project, meta, context, as: "context", turn: turn),
           {:ok, object_notices} <- opening_copy(project, meta, objects, turn: turn),
           {:ok, meta} <- get(project, meta["id"]) do
        notices = context_notices ++ object_notices
        {:ok, if(notices == [], do: meta, else: Map.put(meta, "notices", notices))}
      end

    case result do
      {:ok, _} = result ->
        result

      {:error, message} ->
        id = meta["id"]
        busy? = message == Copy.busy()

        # This call made the draft, so giving up removes it: a render that never
        # let go gets a clean retry, and a call whose turn is over leaves no draft.
        reset =
          Clay.Assembly.while_idle(
            project(project, meta),
            fn ->
              with {:ok, _} <- remove_draft_path(project, id) do
                cond do
                  not Clay.Agent.turn_live?(project.id, turn) ->
                    :ended

                  busy? ->
                    :removed

                  true ->
                    replace_empty(project, id, meta)
                end
              end
            end,
            Copy.render_wait()
          )

        case reset do
          :ended ->
            {:error, Copy.ended()}

          :removed ->
            {:error, message}

          :reset ->
            {:ok, Map.put(meta, "warning", message)}

          # The draft's render lock never came free. The open failed and this
          # call made the draft, so it goes without the lock. Its id stays
          # reserved, because the render may still write into the folder.
          {:error, :render_busy} ->
            with :ok <- reserve_id(project, id),
                 {:ok, _} <- remove_draft_path(project, id) do
              if Clay.Agent.turn_live?(project.id, turn),
                do: {:error, message},
                else: {:error, Copy.ended()}
            end

          {:error, _} = error ->
            error
        end
    end
  end

  defp option(opts, key, default) when is_list(opts), do: Keyword.get(opts, key, default)

  defp option(opts, key, default) when is_map(opts),
    do: Map.get(opts, key, Map.get(opts, Atom.to_string(key), default))

  defp option(_opts, _key, default), do: default

  defp opening_names(names) when is_list(names) do
    if Enum.all?(names, &is_binary/1), do: :ok, else: {:error, "Name objects as a list of ids."}
  end

  defp opening_names(_), do: {:error, "Name objects as a list of ids."}
  defp opening_plan(_project, [], _opts), do: :ok

  defp opening_plan(project, ids, opts) do
    case Copy.plan(project, ids, opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp opening_copy(_project, _meta, [], _opts), do: {:ok, []}

  defp opening_copy(project, meta, ids, opts) do
    case Copy.copy(project, "main", meta["id"], ids, opts) do
      {:ok, report} -> {:ok, report.notices}
      error -> error
    end
  end

  defp available_id(root, stem, n) do
    suffix = if n == 1, do: "", else: "-#{n}"
    id = String.slice(stem, 0, 40 - String.length(suffix)) <> suffix

    if File.exists?(Path.join(root, id), [:raw]) or
         match?({:ok, _}, File.lstat(Path.join(root, @marker <> id), [:raw])),
       do: available_id(root, stem, n + 1),
       else: id
  end

  # Every delete under .clay/drafts resolves its path from the project first,
  # so a .clay/drafts or draft folder swapped for a symlink can't send it
  # outside the project. A swap of .clay/drafts or the draft folder between
  # the check and the delete stays possible. SafePath.rm_rf/1 never follows a
  # subfolder swapped for a link while it deletes. A link made at the path once
  # the folder is gone gets the symlink answer.
  defp remove_draft_path(project, rel) do
    with {:ok, path} <- safe(project, Path.join(@root, rel)) do
      case Clay.SafePath.rm_rf(path) do
        :ok -> {:ok, path}
        {:error, :link} -> {:error, @no_links}
        {:error, reason} -> {:error, "Could not delete the draft's files: #{reason}"}
      end
    end
  end

  defp reserve_id(project, id) do
    with {:ok, marker} <- safe(project, "#{@root}/#{@marker}#{id}") do
      case File.write(marker, "", [:raw, :exclusive]) do
        :ok ->
          :ok

        {:error, :eexist} ->
          if marker?(Path.dirname(marker), id),
            do: :ok,
            else: {:error, "Could not discard the draft: its reservation is not a file"}

        {:error, reason} ->
          {:error, "Could not discard the draft: #{:file.format_error(reason)}"}
      end
    end
  end

  defp relative!(project, file) do
    {:ok, relative} = Projects.relative_path(project, file)
    relative
  end

  defp safe(project, rel) do
    case Projects.safe_path(project, rel) do
      {:ok, file} -> {:ok, file}
      :error -> {:error, @no_links}
    end
  end
end
