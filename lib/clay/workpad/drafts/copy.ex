defmodule Clay.Workpad.Drafts.Copy do
  @moduledoc "Copies named objects and their inputs without changing their neighbours."

  alias Clay.{Assembly, History, Project, Projects, ScadLib, Scene}
  alias Clay.Assembly.Sources
  alias Clay.Scene.{Joint, Math, Object, Volume}
  alias Clay.Workpad.Drafts

  @include ~r/^\s*(?:include|use)\s*<([^>]+)>/m
  @import ~r/\b(?:import|surface)\s*\(\s*(?:file\s*=\s*)?"([^"]+)"/

  @doc "What a copy answers when a render held its folders past `render_wait/0`. Retrying is safe."
  def busy, do: "Clay is still rendering this design, so nothing changed. Try again in a moment."

  @doc "What a copy answers when the turn that asked for it is over."
  def ended, do: "The turn that asked for this has ended, so nothing changed."

  @doc "What a copy with `idle: true` answers once an agent turn runs in the project."
  def started, do: "An agent turn started in this project, so nothing changed."

  @doc "How long a copy waits for a render to release its folders."
  def render_wait, do: Application.get_env(:clay, :draft_render_wait_ms, 30_000)

  @doc """
  Copies objects between main and open drafts. Refusals leave the destination unchanged.
  A copy waits `render_wait/0` for renders and scene edits, then answers `busy/0`. With
  `turn:`, the id of the agent turn that asked, it writes nothing once that turn is over.
  With `idle: true`, Clay's own copy, it writes nothing while any agent turn runs.
  """
  def copy(project, from, to, ids, opts) do
    with :ok <- options(opts) do
      if option(opts, :person) == true and to == "main" do
        History.hold(
          project,
          "user",
          fn save -> do_copy(project, from, to, ids, opts, save) end,
          allow_empty: true
        )
      else
        do_copy(project, from, to, ids, opts, nil)
      end
    end
  end

  defp do_copy(project, from, to, ids, opts, save) do
    with :ok <- options(opts),
         {:ok, src, _src_meta} <- side(project, from),
         {:ok, dst, _dst_meta} <- side(project, to),
         :ok <- different(src, dst),
         :ok <- context_destination(to, opts) do
      # Copy, discard and render share these locks. Sorted scene locks keep edits off
      # the source and the destination until the copy returns, so the draft.json
      # bookkeeping, staged renders and Main's baseline all see the copied scene.
      locked([src, dst], render_wait(), fn ->
        with {:ok, _, src_meta} <- side(project, from),
             {:ok, _, dst_meta} <- side(project, to),
             {:ok, _} <- read_source_scene(dst),
             {:ok, initial} <- plan(src, ids, opts),
             :ok <- matches_preview(src, dst, initial, opts),
             :ok <- rendered(src, initial, from, to),
             {:ok, prepared} <- plan(src, ids, opts),
             :ok <- matches_preview(src, dst, prepared, opts),
             :ok <- turn_live(project, opts) do
          prepared = Map.merge(prepared, %{from: from, to: to, meta: src_meta, root: project})
          before = if to == "main", do: Drafts.object_hashes(dst)
          before_work = Drafts.work_hashes(dst)
          fingerprint = if to == "main", do: History.fingerprint(dst)

          result =
            Scene.change(dst, fn scene ->
              with {:ok, merged, report} <- merge(scene, prepared, dst, opts),
                   :ok <- Scene.validate(merged),
                   {:ok, revision} <- before_take(dst, save),
                   :ok <- write_files(dst, report.files) do
                {:ok, merged, Map.put(report, :before_revision, revision)}
              end
            end)

          with {:ok, report} <- result do
            remember(project, src, dst, src_meta, dst_meta, prepared, report, before_work, before)
            unless prepared.context, do: stage_renders(src, dst, report)

            if to == "main" do
              Drafts.save_main(
                dst,
                Map.put(report.files, ".clay/scene.json", File.read!(Scene.path(dst))),
                report.reused
              )

              log_copy(dst, from, ids, report, before, fingerprint)
              if save, do: save.("Took #{Enum.join(ids, ", ")} from a draft")
            else
              Clay.Chat.broadcast(Project.key(project), {:area, :updated, to, :pull})
            end

            {:ok, Map.merge(report, %{from: from, to: to})}
          end
        end
      end)
    end
  rescue
    e in [File.Error, File.CopyError, File.RenameError] ->
      {:error, "Could not copy: #{Exception.message(e)}"}
  end

  @doc """
  Previews the exact rendered family and Main baseline a person will take. Waits
  `render_wait/0` for renders, then answers `busy/0`.
  """
  def preview_take(project, from, ids) do
    with {:ok, src, _meta} <- side(project, from),
         :ok <- different(src, project) do
      locked([src, project], render_wait(), fn ->
        with {:ok, _, meta} <- side(project, from),
             {:ok, initial} <- plan(src, ids, replace: true),
             :ok <- rendered(src, initial, from, "main"),
             {:ok, prepared} <- plan(src, ids, replace: true),
             prepared = Map.merge(prepared, %{from: from, to: "main", meta: meta, root: project}),
             {:ok, scene} <- Scene.read(project),
             {:ok, merged, report} <- merge(scene, prepared, project, replace: true),
             :ok <- Scene.validate(merged) do
          {:ok,
           %{
             from: from,
             ids: ids,
             token: preview_token(src, project, prepared),
             copied: report.copied,
             names: Enum.map(prepared.objects, &(&1.name || &1.id)),
             notices: report.notices
           }}
        end
      end)
    end
  end

  defp matches_preview(src, dst, prepared, opts) do
    case option(opts, :preview) do
      nil ->
        :ok

      token ->
        if token == preview_token(src, dst, prepared),
          do: :ok,
          else: {:error, "The draft or Main changed. Preview Take again."}
    end
  end

  defp preview_token(src, dst, plan) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary(
        {src.dir, Map.take(plan, [:scene, :ids, :objects, :used, :files, :joints]),
         History.fingerprint(dst)},
        [:deterministic]
      )
    )
    |> Base.encode16(case: :lower)
  end

  defp before_take(_project, nil), do: {:ok, nil}

  defp before_take(project, save) do
    case save.("Before taking draft parts") do
      {:ok, entry} -> {:ok, entry["n"]}
      :unchanged -> {:ok, hd(History.list(project))["n"]}
      error -> error
    end
  end

  @doc "Portable object fingerprints for a comparison's three-way merge."
  def project_hashes(project) do
    with {:ok, scene} <- Scene.read(project) do
      Enum.reduce_while(scene.objects, {:ok, %{}}, fn object, {:ok, hashes} ->
        case collect_files(project, [object]) do
          {:ok, files} ->
            {inputs, aliases} = portable_files(project, files)

            fields =
              object
              |> Object.to_map()
              |> Map.delete("implicit")
              |> stable_main_name(object, project)
              |> rewrite_values(
                Map.new(aliases, fn {from, to} ->
                  {Path.relative_to(from, project.dir), Path.relative_to(to, "/project")}
                end),
                project.dir
              )

            joints =
              scene.joints |> Enum.filter(&touches?(&1, [object.id])) |> Enum.sort_by(& &1["id"])

            hash =
              :crypto.hash(
                :sha256,
                :erlang.term_to_binary({fields, inputs, joints}, [:deterministic])
              )
              |> Base.encode16(case: :lower)

            {:cont, {:ok, Map.put(hashes, object.id, hash)}}

          error ->
            {:halt, error}
        end
      end)
    end
  end

  @doc "Project-relative input bytes using the same dependency walk as object copies."
  def portable_inputs(%Project{} = project, objects) do
    with {:ok, files} <- collect_files(project, objects) do
      {inputs, _aliases} = portable_files(project, files)
      {:ok, inputs}
    end
  end

  defp portable_files(project, files) do
    aliases =
      Map.new(files, fn {file, _} ->
        {file, Path.join("/project", Path.relative_to(file, project.dir))}
      end)
      |> Map.put(ScadLib.path(project), "/project/.clay/clay.scad")

    inputs =
      files
      |> rewrite_files(aliases, project)
      |> Map.new(fn {file, body} -> {Path.relative_to(file, project.dir), body} end)

    {inputs, aliases}
  end

  # A materialized fork still has the generated Main name. Project naming is
  # metadata, so it must not look like a geometry edit in either copy.
  defp stable_main_name(fields, object, project) do
    if (object.implicit? and object.id == "main") or
         (object.id == "main" and object.name == project.title and
            object.source["type"] == "scad" and object.source["file"] == project.main),
       do: Map.delete(fields, "name"),
       else: fields
  end

  @doc "Checks a proposal copy without changing Main or rendering."
  def preview_project(src, dst, baseline, opts \\ []) do
    with :ok <- unchanged_pick(dst, Keyword.get(opts, :expected_objects)) do
      case Keyword.get(opts, :restore_revision) do
        nil -> preview_current_project(src, dst, baseline)
        revision -> preview_replacement(src, dst, baseline, revision)
      end
    end
  end

  defp unchanged_pick(_dst, nil), do: :ok

  defp unchanged_pick(dst, expected) do
    with {:ok, current} <- project_hashes(dst) do
      changed =
        Enum.find(
          Enum.sort(Enum.uniq(Map.keys(current) ++ Map.keys(expected))),
          &(current[&1] != expected[&1])
        )

      if changed, do: {:error, repick_error(changed)}, else: :ok
    end
  end

  @doc false
  def repick_error(id),
    do:
      "You changed #{id} after picking. Undo your pick first, or keep your edit and start a new comparison."

  defp preview_replacement(src, dst, baseline, revision) do
    directory = Project.path(dst, "proposals/preview-" <> Ecto.UUID.generate())
    scratch = %{dst | dir: directory}

    try do
      with {:ok, files} <- History.revision_files(dst, revision) do
        File.mkdir_p!(Project.clay_dir(scratch))

        incoming_paths =
          Map.new(Map.keys(files), &{Path.join(dst.dir, &1), Path.join(scratch.dir, &1)})

        incoming_paths = Map.put(incoming_paths, ScadLib.path(dst), ScadLib.path(scratch))

        for {rel, bytes} <- files do
          {:ok, target} = Projects.safe_path(scratch, rel)
          File.mkdir_p!(Path.dirname(target))

          bytes =
            cond do
              Path.extname(rel) == ".scad" ->
                Sources.rewrite_paths(bytes, Path.join(dst.dir, rel), incoming_paths)

              true ->
                bytes
            end

          File.write!(target, bytes, [:raw])
        end

        with {:ok, prepared} <- preview_current_project(src, scratch, baseline) do
          # Plan against the saved design, then publish the entire replacement
          # through the same rollback journal as an ordinary first pick.
          writes = Map.merge(Map.delete(files, ".clay/scene.json"), prepared.report.files)
          paths = Map.new(Map.keys(writes), &{Path.join(scratch.dir, &1), Path.join(dst.dir, &1)})
          paths = Map.put(paths, ScadLib.path(scratch), ScadLib.path(dst))

          writes =
            Map.new(writes, fn {rel, bytes} ->
              body =
                if Path.extname(rel) == ".scad",
                  do: Sources.rewrite_paths(bytes, Path.join(scratch.dir, rel), paths),
                  else: bytes

              {rel, body}
            end)

          removed =
            for file <- Path.wildcard(Path.join(dst.dir, "*.scad")),
                rel = Path.basename(file),
                not Map.has_key?(writes, rel),
                into: %{},
                do: {rel, nil}

          removed =
            if Map.has_key?(writes, ".clay/guide.json"),
              do: removed,
              else: Map.put(removed, ".clay/guide.json", nil)

          {:ok,
           %{
             prepared
             | report: %{prepared.report | files: Map.merge(removed, writes)}
           }}
        end
      end
    after
      File.rm_rf(directory)
    end
  end

  defp preview_current_project(src, dst, baseline) do
    with {:ok, source} <- Scene.read(src),
         {:ok, destination} <- Scene.read(dst),
         {:ok, incoming_hashes} <- project_hashes(src),
         {:ok, current_hashes} <- project_hashes(dst),
         {:ok, changed} <- project_changes(baseline, incoming_hashes, current_hashes),
         true <- changed != [] || {:error, "This proposal has no changes in Main to pick"},
         objects = Enum.filter(source.objects, &(&1.id in changed)),
         {:ok, files} <- collect_files(src, objects) do
      destination = Clay.Plugins.Place.drop_placeholder(destination, dst)
      remaining = Enum.reject(destination.objects, &(&1.id in changed))
      joints = Enum.reject(destination.joints, &touches?(&1, changed))

      plan = %{
        src: src,
        scene: source,
        ids: Enum.map(objects, & &1.id),
        objects: objects,
        used: [],
        files: files,
        context: false,
        new_media: true,
        joints: Enum.filter(source.joints, &touches?(&1, changed)),
        from: "proposal",
        to: "main"
      }

      with {:ok, merged, report} <-
             merge(%{destination | objects: remaining, joints: joints}, plan, dst, replace: true),
           :ok <- complete_project_plan(report),
           merged = source_appearance(merged, source, changed),
           :ok <- Scene.validate(merged) do
        {:ok, %{scene: merged, report: report, objects: objects}}
      end
    end
  end

  defp complete_project_plan(report) do
    case Enum.find(report.notices, &String.starts_with?(&1, "Left out")) do
      nil -> :ok
      reason -> {:error, reason}
    end
  end

  @doc "Copies a proposal's changes and deletions, keeping noncolliding edits made in Main."
  def copy_project(src, dst, baseline, opts \\ []) do
    History.hold(
      dst,
      "user",
      fn save ->
        locked([src, dst], :infinity, fn ->
          with {:ok, prepared} <- preview_project(src, dst, baseline, opts),
               :ok <- project_rendered(src, prepared.objects),
               {:ok, before_revision} <-
                 Clay.Proposals.saved_revision(dst, save.("Before picking a proposal")),
               :ok <-
                 Clay.Proposals.PickJournal.run(
                   dst,
                   prepared,
                   before_revision,
                   save,
                   Keyword.get(opts, :persist, fn _ -> :ok end),
                   Keyword.get(opts, :commit, fn _ -> :ok end)
                 ) do
            stage_renders(src, dst, prepared.report)
            Drafts.save_main(dst)
            Clay.Chat.broadcast(Project.key(dst), {:project, :changed})
            {:ok, Map.put(prepared.report, :before_revision, before_revision)}
          end
        end)
      end,
      allow_empty: true
    )
  rescue
    error in [File.Error, File.CopyError, File.RenameError] ->
      {:error, "Could not pick the proposal: #{Exception.message(error)}"}
  end

  defp project_rendered(_src, []), do: :ok
  defp project_rendered(src, objects), do: rendered(src, %{objects: objects}, "proposal", "main")

  defp source_appearance(merged, source, changed) do
    objects =
      Enum.map(merged.objects, fn object ->
        if object.id in changed do
          original = Scene.get(source, object.id)
          %{object | color: original.color, visible: original.visible}
        else
          object
        end
      end)

    %{merged | objects: objects}
  end

  defp project_changes(baseline, proposed, current) do
    changed = changed_ids(baseline, proposed)

    case collisions(baseline, proposed, current) do
      [collision | _] ->
        {:error, changed_in_main(collision) <> ". " <> Clay.Proposals.Outcome.by_part() <> "."}

      [] ->
        {:ok, Enum.reject(changed, &(current[&1] == proposed[&1]))}
    end
  end

  @doc """
  Says that Main changed `part` since the comparison started. Every message
  about a collision with Main starts here and goes on to what the person can
  do. Each caller adds that sentence, `project_changes/3` included. The part
  goes in as given: an agent acts on a part id as it reads it.
  """
  def changed_in_main(part), do: "Main changed #{part} since this comparison started"

  @doc """
  The parts a proposal changed from the baseline that Main also changed, to
  something else. Takes object fingerprints from `project_hashes/1`.
  """
  def collisions(baseline, proposed, current) do
    Enum.filter(
      changed_ids(baseline, proposed),
      &(current[&1] != baseline[&1] and current[&1] != proposed[&1])
    )
  end

  defp changed_ids(baseline, proposed) do
    (Map.keys(baseline) ++ Map.keys(proposed))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.filter(&(proposed[&1] != baseline[&1]))
  end

  @doc "Reads a copy's objects, families, file bytes and joints. It writes and renders nothing."
  def plan(%Project{} = src, ids, opts) do
    with :ok <- options(opts),
         :ok <- names(ids, opts),
         {:ok, scene} <- read_source_scene(src),
         :ok <- named(scene, ids),
         :ok <- exportable(src, scene, ids, opts) do
      if option(opts, :as) == "context" do
        context_plan(src, scene, ids)
      else
        objects =
          if option(opts, :owned),
            do: family(scene, ids),
            else: used_family(src, scene, family(scene, ids))

        used = Enum.map(objects, & &1.id) -- Enum.map(family(scene, ids), & &1.id)

        with {:ok, files} <- collect_files(src, objects) do
          {:ok,
           %{
             src: src,
             scene: scene,
             ids: ids,
             objects: objects,
             used: used,
             files: files,
             context: false,
             joints: Enum.filter(scene.joints, &touches?(&1, Enum.map(objects, fn o -> o.id end)))
           }}
        end
      end
    end
  end

  defp read_source_scene(%Project{area: area} = project) when not is_nil(area),
    do: Drafts.read_scene(project)

  defp read_source_scene(project), do: Scene.read(project)

  @doc "The named objects, volumes, plugin sources and hardware, in scene order."
  def family(%Scene{} = scene, ids) when is_list(ids) do
    grow_family(scene, MapSet.new(ids))
  end

  def family(%Scene{} = scene, id), do: family(scene, [id])

  defp grow_family(scene, ids) do
    more =
      for o <- scene.objects,
          MapSet.member?(ids, o.id),
          related <- Volume.on(scene, o.id) ++ Scene.sources_of(scene, o.id),
          reduce: ids do
        acc -> MapSet.put(acc, related.id)
      end

    more =
      for %Object{role: "hardware"} = o <- scene.objects,
          MapSet.member?(more, o.parent) or
            Enum.any?(Map.keys(o.holes || %{}), &MapSet.member?(more, &1)),
          reduce: more do
        acc -> MapSet.put(acc, o.id)
      end

    if MapSet.equal?(more, ids),
      do: Enum.filter(scene.objects, &MapSet.member?(ids, &1.id)),
      else: grow_family(scene, more)
  end

  defp used_family(src, scene, objects) do
    ids = Enum.map(objects, & &1.id)

    used =
      for o <- objects, {_kind, id} <- Assembly.uses(src, o.id), Scene.get(scene, id), do: id

    expanded = family(scene, Enum.uniq(ids ++ used))
    if length(expanded) == length(objects), do: objects, else: used_family(src, scene, expanded)
  end

  @doc "Checks clashes and prepares new scene and file writes. Nothing is written here."
  def merge(%Scene{} = scene, plan, %Project{} = dst, opts) do
    original = scene
    replace? = option(opts, :replace) == true
    remove = option(opts, :remove) || []
    endpoints = for j <- scene.joints, j["id"] in remove, id <- [j["a"], j["b"]], do: id

    with :ok <- unchanged(dst, scene, plan, Enum.uniq(plan.ids ++ remove ++ endpoints)),
         {:ok, scene, removed_ids} <- remove_named(scene, plan, dst, opts),
         before_placeholder = Enum.map(scene.objects, & &1.id),
         scene =
           if(
             plan[:to] == "main" and plan.ids != [] and
               not Enum.any?(scene.objects, fn object ->
                 object.id in plan.ids and Projects.placeholder?(dst, object.source["file"])
               end),
             do: Clay.Plugins.Place.drop_placeholder(scene, dst),
             else: scene
           ),
         removed_ids = removed_ids ++ (before_placeholder -- Enum.map(scene.objects, & &1.id)),
         removal_changes = for(o <- original.objects, Scene.get(scene, o.id) != o, do: o.id),
         existing = Map.new(scene.objects, &{&1.id, &1}),
         replaced = Enum.filter(plan.ids, &Map.has_key?(existing, &1)),
         :ok <- clashes(replaced, replace?, plan),
         {:ok, removed} <- removals(scene, plan, replaced),
         {:ok, incoming, notices} <- incoming(scene, plan, removed),
         remaining = Enum.reject(scene.objects, &(&1.id in removed)),
         :ok <- parents(incoming, remaining, plan),
         {:ok, files, paths} <- file_plan(dst, plan, incoming, remaining) do
      {objects, notices} = place(incoming, remaining, existing, paths, plan.src.dir, notices)

      candidates = Enum.reject(plan.joints, &(&1["id"] in removed_ids))

      {joints, notices} =
        joints(scene.joints, candidates, objects, replaced, replace?, notices)

      notices =
        if replace? and plan[:to] == "main",
          do: kept_joint_notices(scene.joints, plan.scene, objects, replaced, notices),
          else: notices

      merged = %{scene | objects: objects, joints: joints}
      copied = Enum.map(incoming, & &1.id)

      reused =
        for {file, bytes} <- plan.files,
            rel = Path.relative_to(file, plan.src.dir),
            String.starts_with?(rel, ".clay/media/"),
            {:ok, destination} <- [Map.fetch(paths, rel)],
            into: %{},
            do: {destination, bytes}

      {:ok, merged,
       %{
         objects: plan.ids,
         family: copied -- plan.ids,
         copied: copied,
         removed: removed_ids,
         removal_changes: removal_changes,
         files: files,
         reused: reused,
         renamed: Map.filter(paths, fn {old, new} -> old != new end),
         notices: Enum.reverse(notices)
       }}
    end
  end

  defp clashes([], _replace?, _plan), do: :ok
  defp clashes(_ids, true, _plan), do: :ok

  defp clashes([id | _], false, plan),
    do:
      {:error,
       "#{id} is already in #{Map.get(plan, :to, "the destination")}. Pass replace: true to replace it."}

  defp unchanged(dst, scene, plan, ids) do
    moved = Drafts.origin_changes(Map.get(plan, :root, dst), plan[:meta] || %{})

    Enum.reduce_while(ids, :ok, fn id, :ok ->
      if is_binary(moved[id]) and moved[id] == Map.get(plan, :to) do
        base = get_in(plan, [:meta, "pulled", id])
        now = Drafts.object_hash(dst, scene, id)
        changes = if now, do: changed_fields(base, now), else: "it was deleted"

        {:halt,
         {:error,
          "Not copied. #{id} changed in #{plan.to} since you pulled it: #{changes}. Copy it into this draft again with replace: true, redo your change, and copy it back."}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp remove_named(scene, plan, dst, opts) do
    ids = option(opts, :remove) || []
    overlap = Enum.map(plan.objects, & &1.id) |> Enum.find(&(&1 in ids))
    joint_ids = Enum.map(scene.joints, & &1["id"])
    missing = Enum.find(ids, &(is_nil(Scene.get(scene, &1)) and &1 not in joint_ids))

    cond do
      overlap ->
        {:error, "#{overlap} can't be copied and removed in the same call."}

      missing ->
        {:error, "No object or joint #{missing} in the destination."}

      true ->
        joints =
          for j <- scene.joints, j["id"] not in ids do
            if j["retained_by"] in ids, do: Map.delete(j, "retained_by"), else: j
          end

        Enum.reduce_while(ids -- joint_ids, {:ok, %{scene | joints: joints}, ids}, fn id,
                                                                                      {:ok, acc,
                                                                                       _} ->
          if Scene.get(acc, id) do
            case Scene.without_object(acc, id, Scene.cached_anchors(dst)) do
              {:ok, changed, _} -> {:cont, {:ok, changed, ids}}
              error -> {:halt, error}
            end
          else
            {:cont, {:ok, acc, ids}}
          end
        end)
    end
  end

  defp changed_fields(base, now) do
    for(
      group <- ~w(fields family files),
      key <- Enum.uniq(Map.keys(base[group] || %{}) ++ Map.keys(now[group] || %{})),
      get_in(base, [group, key]) != get_in(now, [group, key]),
      do: key
    )
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp removals(scene, plan, replaced) do
    removable =
      family(scene, replaced)
      |> Enum.reject(fn o ->
        o.role == "hardware" and Enum.any?(Map.keys(o.holes || %{}), &(&1 not in replaced))
      end)
      |> Enum.map(& &1.id)

    shared_source =
      Enum.find(scene.objects, fn o ->
        o.id not in removable and Enum.any?(Scene.sources_of(scene, o.id), &(&1.id in removable))
      end)

    if shared_source,
      do:
        {:error,
         "#{shared_source.id} still uses the source of #{Enum.join(replaced, ", ")}. Copy those parts together."},
      else: auxiliary_clashes(scene, plan, removable)
  end

  defp auxiliary_clashes(scene, plan, removed) do
    Enum.reduce_while(plan.objects, {:ok, removed}, fn o, acc ->
      old = Scene.get(scene, o.id)

      cond do
        old && o.role in ~w(source volume) &&
            (old.role != o.role or old.parent != o.parent) ->
          {:halt,
           {:error,
            "#{o.id} belongs to #{old.parent || old.role} in the destination, not #{o.parent || o.role}."}}

        is_nil(old) or o.id in removed or o.id in plan.used ->
          {:cont, acc}

        o.role == "hardware" and old.role == "hardware" and o.id not in plan.ids ->
          {:cont, acc}

        true ->
          {:halt,
           {:error,
            "#{o.id} already belongs to another object in the destination. Copying would change it."}}
      end
    end)
  end

  defp incoming(scene, plan, removed) do
    {objects, notices} =
      Enum.reduce(plan.objects, {[], []}, fn o, {objects, notices} ->
        old = Scene.get(scene, o.id)

        cond do
          old && o.id in plan.used ->
            {objects, ["Used #{Map.get(plan, :to, "the destination")}'s #{o.id}." | notices]}

          old && o.id not in removed && o.id not in plan.ids ->
            {objects, ["Kept the destination's #{o.id}." | notices]}

          true ->
            {[o | objects], notices}
        end
      end)

    objects = Enum.reverse(objects)
    frozen = get_in(plan, [:meta, "context"]) || %{}

    case Enum.find(objects, &Map.has_key?(frozen, &1.id)) do
      nil -> {:ok, objects, notices}
      o -> {:error, "#{o.id} is context in this draft, so it can't be copied out."}
    end
  end

  defp parents(incoming, remaining, plan) do
    ids = MapSet.new(incoming ++ remaining, & &1.id)

    case Enum.find(incoming, &(&1.parent && not MapSet.member?(ids, &1.parent))) do
      nil ->
        :ok

      o ->
        {:error,
         "#{o.id} sits on #{o.parent}, which isn't in #{Map.get(plan, :to, "the destination")}. Copy #{o.parent} too, or bring it first with as: \"context\"."}
    end
  end

  defp place(incoming, remaining, existing, paths, source_dir, notices) do
    ids = Enum.map(incoming ++ remaining, & &1.id)

    Enum.reduce(incoming, {remaining, notices}, fn o, {objects, notices} ->
      old = existing[o.id]

      attrs =
        o |> Map.put(:implicit?, false) |> Object.to_map() |> rewrite_values(paths, source_dir)

      attrs =
        if Object.default_color?(o.role, o.color) do
          Map.put(attrs, "color", if(old, do: old.color))
        else
          attrs
        end

      attrs = if old, do: Map.put(attrs, "visible", old.visible), else: attrs
      {attrs, notices} = trim_holes(attrs, ids, notices)
      o = attrs |> Scene.part_color(objects) |> Object.from_map()
      {objects ++ [o], notices}
    end)
  end

  defp trim_holes(%{"holes" => holes} = attrs, ids, notices) when is_map(holes) do
    dropped = Map.keys(holes) -- ids

    notices =
      Enum.reduce(
        dropped,
        notices,
        &["Left out #{attrs["id"]}'s holes for #{&1}, which isn't in the destination." | &2]
      )

    {Map.put(attrs, "holes", Map.take(holes, ids)), notices}
  end

  defp trim_holes(attrs, _ids, notices), do: {attrs, notices}

  defp kept_joint_notices(existing, source, objects, replaced, notices) do
    names = Map.new(objects, &{&1.id, &1.name || &1.id})

    for joint <- existing,
        touches?(joint, replaced),
        not is_nil(Scene.get(source, joint["a"])) and not is_nil(Scene.get(source, joint["b"])),
        not Enum.any?(source.joints, &(&1["id"] == joint["id"])),
        reduce: notices do
      acc ->
        notice =
          "Main keeps joint #{joint["id"]} between #{names[joint["a"]]} and #{names[joint["b"]]}; " <>
            "the draft doesn't have it. Pass remove: #{inspect([joint["id"]])} to delete it."

        [notice | acc]
    end
  end

  defp joints(existing, candidates, objects, replaced, replace?, notices) do
    candidates = Enum.sort_by(candidates, &is_binary(&1["retained_by"]))

    Enum.reduce(candidates, {existing, notices}, fn j, {acc, notices} ->
      old = Enum.find(acc, &(&1["id"] == j["id"]))

      cond do
        old && not (replace? && touches?(old, replaced)) ->
          {acc, ["Kept the destination's joint #{j["id"]}." | notices]}

        true ->
          rest = Enum.reject(acc, &(&1["id"] == j["id"]))
          errors = Joint.errors(rest ++ [j], objects)
          errors = Enum.filter(errors, &String.starts_with?(&1, j["id"] <> ":"))

          if errors == [],
            do: {rest ++ [j], notices},
            else: {acc, ["Left out joint #{j["id"]}: #{Enum.join(errors, "; ")}." | notices]}
      end
    end)
  end

  defp touches?(joint, ids), do: joint["a"] in ids or joint["b"] in ids

  defp collect_files(src, objects) do
    Enum.reduce_while(objects, {:ok, %{}}, fn o, {:ok, files} ->
      with {:ok, inputs} <- object_files(src, o),
           :ok <- safe_inputs(src, inputs),
           {:ok, bytes} <- read_files(inputs) do
        {:cont, {:ok, Map.merge(files, bytes)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp safe_inputs(src, files) do
    case Enum.find(files, fn file ->
           rel = Path.relative_to(file, src.dir)

           String.starts_with?(rel, ".git/") or rel == ".git" or
             (String.starts_with?(rel, ".clay/") and
                not String.starts_with?(rel, [
                  ".clay/plugins/runs/",
                  ".clay/context/",
                  ".clay/objects/",
                  ".clay/media/"
                ]) and
                rel not in [".clay/reference.stl", ".clay/reference.glb"])
         end) do
      nil -> :ok
      file -> {:error, "#{file} is Clay's state, so it can't be a copied input."}
    end
  end

  defp object_files(src, o) do
    attrs = Object.to_map(o)
    primary = if o.source["type"] in ~w(scad mesh), do: [o.source["file"]], else: []
    fields = file_values(attrs, src)
    run = o.derived && o.derived["run"]

    with {:ok, run_files} <- run_files(src, run),
         {:ok, paths} <- resolve_files(src, Enum.uniq(primary ++ fields)),
         {:ok, paths} <- scad_files(src, paths) do
      siblings =
        for file <- paths,
            Path.extname(file) == ".stl",
            suffix <- [".glb", ".anchors.json"],
            sibling = Path.rootname(file) <> suffix,
            File.exists?(sibling, [:raw]),
            do: sibling

      with {:ok, siblings} <- resolve_files(src, siblings),
           do: {:ok, Enum.uniq(paths ++ siblings ++ run_files)}
    end
  end

  defp file_values(map, src) when is_map(map) do
    Enum.flat_map(map, fn
      {"extras", _value} -> []
      {_key, value} -> file_values(value, src)
    end)
  end

  defp file_values(list, src) when is_list(list), do: Enum.flat_map(list, &file_values(&1, src))

  defp file_values(value, src) when is_binary(value) do
    if String.starts_with?(value, [".clay/", "../", "/"]) or
         File.regular?(Path.expand(value, src.dir), [:raw]), do: [value], else: []
  end

  defp file_values(_value, _src), do: []

  defp library_roots do
    roots =
      [Sources.library_dir(), Application.app_dir(:clay, "priv/hardware")] ++
        String.split(System.get_env("OPENSCADPATH") || "", ":", trim: true)

    Enum.flat_map(roots, fn root ->
      root = Path.expand(root)

      case Projects.safe_path(root, ".") do
        {:ok, real} -> [root, real]
        _ -> [root]
      end
    end)
    |> Enum.uniq()
  end

  @doc "Whether an include or import uses a shared library rather than a project input."
  def library_reference?(src, file, rel) do
    absolute = Path.expand(rel, Path.dirname(file))

    rel in ["clay.scad", ".clay/clay.scad"] or library_file?(src, absolute) or
      (not Enum.any?([absolute, Path.expand(rel, src.dir)], &File.regular?(&1, [:raw])) and
         Enum.any?(library_roots(), &File.regular?(Path.expand(rel, &1), [:raw])))
  end

  defp library_file?(src, file) do
    absolute = Path.expand(file, src.dir)

    absolute == ScadLib.path(src) or
      Projects.relative_path(src, absolute) == {:ok, ".clay/clay.scad"} or
      parent_library?(src, absolute) or
      Enum.any?(library_roots(), &String.starts_with?(absolute, &1 <> "/"))
  end

  defp parent_library?(%Project{area: %{id: id}} = src, file) when is_binary(id) do
    parent = %{src | dir: Path.expand("../../..", src.dir)}

    Path.relative_to(Path.expand(src.dir), parent.dir) == ".clay/drafts/#{id}" and
      Projects.relative_path(parent, file) == {:ok, ".clay/clay.scad"}
  end

  defp parent_library?(_src, _file), do: false

  defp resolve_files(src, files) do
    Enum.reduce_while(files, {:ok, []}, fn rel, {:ok, acc} ->
      if library_file?(src, rel) do
        {:cont, {:ok, acc}}
      else
        with {:ok, file} <- safe_file(src, rel), true <- File.regular?(file, [:raw]) do
          {:cont, {:ok, [file | acc]}}
        else
          false -> {:halt, {:error, "#{rel} doesn't exist. Copy needs all of its files."}}
          error -> {:halt, error}
        end
      end
    end)
  end

  defp scad_files(src, files) do
    Enum.reduce_while(files, {:ok, files}, fn file, {:ok, acc} ->
      if Path.extname(file) == ".scad" and not library_file?(src, file) do
        case walk_scad(src, [file], MapSet.new(), []) do
          {:ok, deps} -> {:cont, {:ok, Enum.uniq(acc ++ deps)}}
          error -> {:halt, error}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  defp walk_scad(_src, [], _seen, acc), do: {:ok, acc}

  defp walk_scad(src, [file | rest], seen, acc) do
    if MapSet.member?(seen, file) or library_file?(src, file) do
      walk_scad(src, rest, seen, acc)
    else
      with {:ok, file} <- safe_file(src, file),
           {:ok, text} <- :file.read_file(file, [:raw]),
           {:ok, refs} <- references(src, file, text) do
        scad = Enum.filter(refs, &(Path.extname(&1) == ".scad"))
        walk_scad(src, rest ++ scad, MapSet.put(seen, file), Enum.uniq([file | refs ++ acc]))
      end
    end
  end

  defp references(src, file, text) do
    refs = for regex <- [@include, @import], [_, rel] <- Regex.scan(regex, text), do: rel

    Enum.reduce_while(refs, {:ok, []}, fn rel, {:ok, acc} ->
      absolute = Path.expand(rel, Path.dirname(file))
      candidate = Enum.find([absolute, Path.expand(rel, src.dir)], &File.regular?(&1, [:raw]))

      cond do
        library_reference?(src, file, rel) ->
          {:cont, {:ok, acc}}

        candidate ->
          case safe_file(src, candidate) do
            {:ok, path} -> {:cont, {:ok, [path | acc]}}
            error -> {:halt, error}
          end

        true ->
          {:halt, {:error, "#{rel} doesn't exist. Copy needs all of its files."}}
      end
    end)
  end

  defp run_files(_src, nil), do: {:ok, []}

  defp run_files(src, run) when is_binary(run) do
    if Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, run) do
      with {:ok, root} <- safe_file(src, ".clay/plugins/runs/#{run}"), do: tree_files(src, root)
    else
      {:error, "Invalid plugin run #{inspect(run)}."}
    end
  end

  defp run_files(_src, _run), do: {:error, "A plugin run must have a name."}

  defp tree_files(src, root) do
    with {:ok, entries} <- File.ls(root) do
      Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
        with {:ok, file} <- safe_file(src, Path.join(root, entry)) do
          if File.dir?(file, [:raw]) do
            case tree_files(src, file) do
              {:ok, files} -> {:cont, {:ok, acc ++ files}}
              error -> {:halt, error}
            end
          else
            {:cont, {:ok, [file | acc]}}
          end
        else
          error -> {:halt, error}
        end
      end)
    else
      {:error, reason} -> {:error, "Could not read #{root}: #{:file.format_error(reason)}"}
    end
  end

  defp read_files(files) do
    Enum.reduce_while(files, {:ok, %{}}, fn file, {:ok, acc} ->
      case :file.read_file(file, [:raw]) do
        {:ok, bytes} ->
          {:cont, {:ok, Map.put(acc, file, bytes)}}

        {:error, reason} ->
          {:halt, {:error, "Could not read #{file}: #{:file.format_error(reason)}"}}
      end
    end)
  end

  defp safe_file(project, file) when is_binary(file) do
    rel = Path.relative_to(Path.expand(file, project.dir), project.dir)

    cond do
      String.starts_with?(rel, [".clay/drafts/", ".clay/proposals/"]) or
          rel in [".clay/drafts", ".clay/proposals"] ->
        {:error, "#{file} points into another draft. Files must stay inside the source."}

      true ->
        case Projects.safe_path(project, file) do
          {:ok, resolved} ->
            with {:ok, relative} <- Projects.relative_path(project, resolved),
                 do: {:ok, Path.join(project.dir, relative)}

          :error ->
            {:error,
             "#{file} points outside the source or through a symlink. Files must stay inside the source."}
        end
    end
  end

  defp safe_file(_project, file), do: {:error, "Invalid file path #{inspect(file)}."}

  defp file_plan(dst, plan, incoming, remaining) do
    needed = if plan.context, do: {:ok, plan.files}, else: collect_files(plan.src, incoming)

    with {:ok, needed} <- needed,
         {:ok, protected} <- collect_files(dst, remaining) do
      # Frozen context files are already in the plan rather than in the source scene.
      files = if plan.context, do: plan.files, else: Map.take(plan.files, Map.keys(needed))
      protected = MapSet.new(Map.keys(protected))

      paths =
        Map.new(files, fn {file, _} ->
          {file, Path.join(dst.dir, Path.relative_to(file, plan.src.dir))}
        end)

      with {:ok, files} <- reuse_media(dst, plan.src, files, Map.get(plan, :new_media, false)) do
        rename_files(dst, plan, files, protected, paths, 0)
      end
    end
  end

  defp reuse_media(dst, src, files, new_media?) do
    Enum.reduce_while(files, {:ok, %{}}, fn {file, bytes}, {:ok, copies} ->
      rel = Path.relative_to(file, src.dir)

      if String.starts_with?(rel, ".clay/media/") do
        with {:ok, destination} <- safe_file(dst, rel) do
          case :file.read_file(destination, [:raw]) do
            {:ok, ^bytes} ->
              {:cont, {:ok, copies}}

            {:error, :enoent} when new_media? ->
              {:cont, {:ok, Map.put(copies, file, bytes)}}

            _ ->
              {:halt,
               {:error,
                "#{rel} is an uploaded input that is missing or changed in the destination. Use the same project upload in both places before copying."}}
          end
        else
          error -> {:halt, error}
        end
      else
        {:cont, {:ok, Map.put(copies, file, bytes)}}
      end
    end)
  end

  defp rename_files(_dst, _plan, _files, _protected, _paths, 100),
    do: {:error, "Too many file clashes. Use a fresh draft."}

  defp rename_files(dst, plan, files, protected, paths, round) do
    aliases = Map.put(paths, ScadLib.path(plan.src), ScadLib.path(dst))

    aliases =
      case Projects.safe_path(plan.src, ScadLib.path(plan.src)) do
        {:ok, real} -> Map.put(aliases, real, ScadLib.path(dst))
        _ -> aliases
      end

    rewritten = rewrite_files(files, aliases, plan.src)

    clash =
      Enum.find(rewritten, fn {source, bytes} ->
        MapSet.member?(protected, paths[source]) and different_bytes?(paths[source], bytes)
      end)

    case clash do
      nil ->
        relative =
          Map.new(paths, fn {old, new} ->
            {Path.relative_to(old, plan.src.dir), Path.relative_to(new, dst.dir)}
          end)

        writes =
          Map.new(rewritten, fn {source, bytes} ->
            {Path.relative_to(paths[source], dst.dir), bytes}
          end)

        with :ok <- writable(dst, writes), do: {:ok, writes, relative}

      {source, bytes} ->
        suffix = String.replace(Map.get(plan, :from, "copy"), "-", "_")
        paths = rename_clash(paths, source, suffix, bytes)
        rename_files(dst, plan, files, protected, paths, round + 1)
    end
  end

  defp mesh_siblings(paths, source, target) do
    if Path.extname(source) == ".stl" do
      for suffix <- [".glb", ".anchors.json"], reduce: paths do
        acc ->
          sibling = Path.rootname(source) <> suffix

          if Map.has_key?(acc, sibling),
            do: Map.put(acc, sibling, Path.rootname(target) <> suffix),
            else: acc
      end
    else
      paths
    end
  end

  defp available_file(file, suffix, bytes, reserved, n) do
    ext = Path.extname(file)
    count = if n == 1, do: "", else: "_#{n}"
    candidate = Path.rootname(file) <> "_#{suffix}#{count}" <> ext

    if candidate in reserved or different_bytes?(candidate, bytes),
      do: available_file(file, suffix, bytes, reserved, n + 1),
      else: candidate
  end

  defp different_bytes?(file, bytes) do
    case :file.read_file(file, [:raw]) do
      {:ok, ^bytes} -> false
      {:error, :enoent} -> false
      _ -> true
    end
  end

  defp rename_clash(paths, source, suffix, bytes) do
    case Regex.run(~r|\A(.*?/\.clay/plugins/runs/)([^/]+)/|, source) do
      [_, prefix, run] ->
        source_dir = prefix <> run
        target_root = paths[source] |> String.split("/.clay/plugins/runs/") |> hd()
        target_dir = Path.join(target_root, ".clay/plugins/runs/#{run}")
        new_dir = available_directory(target_dir, suffix, 1)

        Map.new(paths, fn {old, new} ->
          {old,
           if(String.starts_with?(old, source_dir <> "/"),
             do: Path.join(new_dir, Path.relative_to(old, source_dir)),
             else: new
           )}
        end)
        |> Map.put(source_dir, new_dir)

      _ ->
        target = available_file(paths[source], suffix, bytes, Map.values(paths), 1)
        Map.put(paths, source, target) |> mesh_siblings(source, target)
    end
  end

  defp available_directory(directory, suffix, n) do
    count = if n == 1, do: "", else: "_#{n}"
    candidate = directory <> "_#{suffix}#{count}"

    if File.exists?(candidate, [:raw]),
      do: available_directory(directory, suffix, n + 1),
      else: candidate
  end

  defp rewrite_files(files, paths, source) do
    Map.new(files, fn {file, bytes} ->
      paths =
        if Path.extname(file) == ".scad" do
          for regex <- [@include, @import], [_, rel] <- Regex.scan(regex, bytes), reduce: paths do
            acc ->
              original = Path.expand(rel, Path.dirname(file))
              fallback = Path.expand(rel, source.dir)

              cond do
                Map.has_key?(acc, original) ->
                  acc

                Map.has_key?(acc, fallback) ->
                  Map.put(acc, original, acc[fallback])

                Path.type(rel) == :relative and library_file?(source, original) and
                    File.regular?(original, [:raw]) ->
                  Map.put(acc, original, original)

                true ->
                  acc
              end
          end
        else
          paths
        end

      rewritten =
        if Path.extname(file) == ".scad",
          do: Sources.rewrite_paths(bytes, file, paths),
          else: bytes

      {file, rewritten}
    end)
  end

  defp rewrite_values(map, paths, source_dir) when is_map(map) do
    rewritten = Map.new(map, fn {k, v} -> {k, rewrite_values(v, paths, source_dir)} end)

    case map do
      %{"run" => run} when is_binary(run) ->
        case paths[".clay/plugins/runs/#{run}"] do
          nil -> rewritten
          directory -> Map.put(rewritten, "run", Path.basename(directory))
        end

      _ ->
        rewritten
    end
  end

  defp rewrite_values(list, paths, source_dir) when is_list(list),
    do: Enum.map(list, &rewrite_values(&1, paths, source_dir))

  defp rewrite_values(value, paths, source_dir) when is_binary(value) do
    rel = Path.relative_to(Path.expand(value, source_dir), source_dir)
    Map.get(paths, rel, value)
  end

  defp rewrite_values(value, _paths, _source_dir), do: value

  @doc "Atomically replaces each file after validating every destination path. Never follows symlinks."
  def write_files(%Project{} = dst, files) when is_map(files) do
    with :ok <- writable(dst, files) do
      staged =
        Enum.map(files, fn {rel, bytes} ->
          {:ok, file} = safe_file(dst, rel)

          {file, file <> ".copy-#{System.unique_integer([:positive])}.tmp", bytes,
           :file.read_file(file, [:raw])}
        end)

      try do
        Enum.each(staged, fn {file, tmp, bytes, _} ->
          File.mkdir_p!(Path.dirname(file))
          File.write!(tmp, bytes, [:raw])
        end)

        Enum.each(staged, fn {file, tmp, _, _} -> File.rename!(tmp, file) end)
        :ok
      rescue
        e in [File.Error, File.RenameError] ->
          Enum.each(staged, fn {file, _, _, original} ->
            case original do
              {:ok, bytes} -> File.write(file, bytes, [:raw])
              {:error, :enoent} -> File.rm(file)
              _ -> :ok
            end
          end)

          {:error, "Could not copy files: #{Exception.message(e)}"}
      after
        Enum.each(staged, fn {_, tmp, _, _} -> File.rm(tmp) end)
      end
    end
  end

  defp writable(dst, files) do
    Enum.reduce_while(files, :ok, fn {rel, _bytes}, :ok ->
      case safe_file(dst, rel) do
        {:ok, file} ->
          case File.lstat(file, [:raw]) do
            {:ok, %{type: :regular}} -> {:cont, :ok}
            {:error, :enoent} -> {:cont, :ok}
            _ -> {:halt, {:error, "#{rel} isn't a writable file."}}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  defp context_plan(src, scene, ids) do
    anchors = Scene.cached_anchors(src)

    Enum.reduce_while(ids, {:ok, [], %{}}, fn id, {:ok, objects, files} ->
      o = Scene.get(scene, id)
      mesh = Assembly.stl_path(src, id)
      rel = ".clay/context/#{id}.stl"

      with {:ok, mesh} <- safe_file(src, mesh), {:ok, bytes} <- :file.read_file(mesh, [:raw]) do
        object = %Object{
          id: id,
          name: o.name,
          role: "context",
          source: %{"type" => "mesh", "file" => rel},
          transform: scene |> Scene.world_matrix(id, anchors, 0) |> Math.decompose(),
          color: nil
        }

        sidecar = Path.join(src.dir, ".clay/context/#{id}.anchors.json")

        files =
          files
          |> Map.put(Path.join(src.dir, rel), bytes)
          |> Map.put(sidecar, Jason.encode!(Map.get(anchors, id, %{})))

        {:cont, {:ok, objects ++ [object], files}}
      else
        _ -> {:halt, {:error, "#{id} has no render yet. Call look first."}}
      end
    end)
    |> case do
      {:ok, objects, files} ->
        {:ok,
         %{
           src: src,
           scene: scene,
           ids: ids,
           objects: objects,
           used: [],
           files: files,
           joints: [],
           context: true
         }}

      error ->
        error
    end
  end

  defp exportable(src, scene, ids, opts) do
    meta = read_json(Project.path(src, "draft.json")) || %{}

    Enum.reduce_while(ids, :ok, fn id, :ok ->
      o = Scene.get(scene, id)

      cond do
        Map.has_key?(meta["context"] || %{}, id) ->
          {:halt, {:error, "#{id} is context in this draft, so it can't be copied out."}}

        option(opts, :as) == "context" and o.role not in ~w(part fixture context) ->
          {:halt, {:error, "Only parts, fixtures and context objects can be context."}}

        option(opts, :as) == "context" ->
          {:cont, :ok}

        o.role == "context" ->
          {:halt, {:error, "#{id} is context in this draft, so it can't be copied out."}}

        o.role == "reference" ->
          {:halt, {:error, "The reference scan is already everywhere."}}

        o.role == "source" ->
          {:halt, {:error, "#{id} is a plugin source. Name its part instead."}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp names([], opts) do
    if option(opts, :remove) not in [nil, []],
      do: :ok,
      else: {:error, "Name at least one object in objects, or an id in remove."}
  end

  defp names(ids, _opts) when is_list(ids) and ids != [] do
    if Enum.all?(ids, &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9_]+\z/, &1))) and
         Enum.uniq(ids) == ids, do: :ok, else: {:error, "objects must name distinct object ids."}
  end

  defp names(_, _), do: {:error, "Name at least one object in objects."}

  defp named(scene, ids) do
    case Enum.find(ids, &is_nil(Scene.get(scene, &1))) do
      nil -> :ok
      id -> {:error, "No object #{id} in the source."}
    end
  end

  defp options(opts) when is_list(opts) do
    if Keyword.keyword?(opts),
      do: options(Map.new(opts)),
      else: {:error, "Copy options must be an object."}
  end

  defp options(opts) when is_map(opts) do
    cond do
      option(opts, :as) not in [nil, "context"] ->
        {:error, "as can only be \"context\"."}

      option(opts, :replace) not in [nil, true, false] ->
        {:error, "replace must be true or false."}

      option(opts, :remove) != nil and not valid_removals?(option(opts, :remove)) ->
        {:error, "remove must name distinct object or joint ids."}

      true ->
        :ok
    end
  end

  defp options(_), do: {:error, "Copy options must be an object."}

  defp valid_removals?(ids) when is_list(ids),
    do:
      Enum.all?(ids, &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9_]+\z/, &1))) and
        Enum.uniq(ids) == ids

  defp valid_removals?(_), do: false
  defp option(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp option(opts, key), do: Map.get(opts, key, Map.get(opts, Atom.to_string(key)))

  defp side(project, "main"), do: {:ok, project, nil}

  defp side(project, id) do
    with {:ok, meta} <- Drafts.get(project, id), do: {:ok, Drafts.project(project, meta), meta}
  end

  defp different(%{dir: dir}, %{dir: dir}),
    do: {:error, "from and to must be different drafts or main."}

  defp different(_src, _dst), do: :ok

  defp context_destination("main", opts) do
    if option(opts, :as) == "context",
      do: {:error, "Frozen context can only go into a draft."},
      else: :ok
  end

  defp context_destination(_to, _opts), do: :ok

  defp rendered(_src, %{ids: []}, _from, _to), do: :ok

  defp rendered(src, plan, from, "main") when from != "main" do
    case Assembly.render(src, views: false, broadcast: not is_nil(src.area)) do
      {:ok, _} ->
        :ok

      {:error, errors} when is_map(errors) ->
        ids = Enum.map(plan.objects, & &1.id)

        case Enum.find(ids, &Map.has_key?(errors, &1)) do
          nil -> :ok
          id -> {:error, "#{id} doesn't render, so it can't go to main. #{errors[id]}"}
        end

      {:error, message} ->
        {:error, message}
    end
  end

  defp rendered(_src, _plan, _from, _to), do: :ok

  # The slow part of a copy is rendering its source, so the turn is checked last.
  defp turn_live(project, opts) do
    cond do
      option(opts, :idle) == true and Clay.Agent.turn(project.id) -> {:error, started()}
      Clay.Agent.turn_live?(project.id, option(opts, :turn)) -> :ok
      true -> {:error, ended()}
    end
  end

  # `wait` bounds the wait for every render lock and then every scene lock, together.
  # Scene locks are taken under the render locks, so an edit that holds a scene past the
  # deadline gets busy/0 too and frees the render locks. The OpenSCAD and clay-py runs
  # under them stop at their own deadlines (Assembly.while_idle/3).
  defp locked(projects, wait, fun) do
    projects = Enum.sort_by(projects, & &1.dir)
    deadline = if wait != :infinity, do: System.monotonic_time(:millisecond) + wait
    idle(projects, deadline, fn -> scene_locks(projects, deadline, fun) end)
  end

  defp idle([], _deadline, fun), do: fun.()

  defp idle([project | rest], nil, fun),
    do: Assembly.while_idle(project, fn -> idle(rest, nil, fun) end)

  defp idle([project | rest], deadline, fun) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case Assembly.while_idle(project, fn -> {:idle, idle(rest, deadline, fun)} end, left) do
      {:idle, result} -> result
      {:error, :render_busy} -> {:error, busy()}
    end
  end

  defp scene_locks([], _deadline, fun), do: fun.()

  # Scene.change on the destination runs inside these and keeps them held.
  defp scene_locks([project | rest], deadline, fun) do
    case Scene.locked(project, fn -> {:held, scene_locks(rest, deadline, fun)} end, deadline) do
      {:held, result} -> result
      {:error, :scene_busy} -> {:error, busy()}
    end
  end

  defp remember(root, src, dst, src_meta, dst_meta, plan, report, before_work, before) do
    {:ok, scene} = Scene.read(dst)
    source_work = Drafts.work_hashes(src)
    destination_work = Drafts.work_hashes(dst)

    if dst_meta do
      update_meta(dst, fn meta ->
        meta =
          Enum.reduce(before_work, meta, fn {id, before_hash}, acc ->
            if get_in(meta, ["clean", id]) == before_hash,
              do: put_in(acc, ["clean", id], destination_work[id]),
              else: acc
          end)

        Enum.reduce(report.copied, meta, fn id, acc ->
          inherited = get_in(src_meta || %{}, ["pulled", id])
          snapshot = Drafts.object_hash(src, plan.scene, id)
          pulled = inherited || Map.put(snapshot, "from", plan.from)

          if plan.context do
            put_in(acc, ["context", id], Map.put(snapshot, "from", plan.from))
          else
            acc =
              acc
              |> put_in(["pulled", id], pulled)
              |> update_in(["context"], &Map.delete(&1 || %{}, id))

            if plan.from == "main" or get_in(src_meta || %{}, ["clean", id]) == source_work[id] do
              put_in(acc, ["clean", id], destination_work[id])
            else
              update_in(acc, ["clean"], &Map.delete(&1 || %{}, id))
            end
          end
        end)
      end)
    end

    if src_meta do
      update_meta(src, fn meta ->
        meta =
          if plan.to == "main" do
            removed = Enum.filter(report.removed, &Map.has_key?(before, &1))

            meta
            |> Map.update("pulled", %{}, &Map.drop(&1, removed))
            |> Map.update("clean", %{}, &Map.drop(&1, removed))
          else
            meta
          end

        settled =
          if plan.to == "main" and report.removed != [],
            do: Enum.filter(Map.keys(source_work), &same_work?(src, plan.scene, dst, scene, &1)),
            else: []

        Enum.reduce(Enum.uniq(report.copied ++ settled), meta, fn id, acc ->
          snapshot = Drafts.object_hash(dst, scene, id)

          acc = put_in(acc, ["clean", id], source_work[id])

          if plan.to == "main" do
            added = not Map.has_key?(before, id) or get_in(meta, ["pulled", id, "added"]) == true

            priors =
              if is_binary(before_work[id]) and
                   get_in(meta, ["pulled", id, "hash"]) == before_work[id],
                 do: List.wrap(get_in(meta, ["pulled", id, "prior"])),
                 else: []

            snapshot =
              Map.merge(snapshot, %{
                "from" => "main",
                "added" => added,
                "prior" => Enum.uniq(List.wrap(before_work[id]) ++ priors)
              })

            put_in(acc, ["pulled", id], snapshot)
          else
            acc
          end
        end)
      end)
    end

    _ = root
    :ok
  end

  defp same_work?(src, source_scene, dst, destination_scene, id) do
    source = Scene.get(source_scene, id)
    destination = Scene.get(destination_scene, id)

    if source && destination do
      auto_colors? =
        Object.default_color?(source.role, source.color) and
          Object.default_color?(destination.role, destination.color)

      normalize = fn snapshot ->
        snapshot = Map.delete(snapshot, "hash")

        if auto_colors?,
          do: update_in(snapshot, ["fields"], &Map.delete(&1, "color")),
          else: snapshot
      end

      normalize.(Drafts.object_hash(src, source_scene, id)) ==
        normalize.(Drafts.object_hash(dst, destination_scene, id))
    else
      false
    end
  end

  defp update_meta(project, fun) do
    file = Project.path(project, "draft.json")
    meta = read_json(file)

    if meta do
      updated =
        meta
        |> Map.put_new("pulled", %{})
        |> Map.put_new("context", %{})
        |> Map.put_new("clean", %{})
        |> fun.()
        |> Map.put("at", DateTime.to_iso8601(DateTime.utc_now()))

      write_files(project, %{".clay/draft.json" => Jason.encode!(updated)})
    end
  end

  @doc false
  def stage_project_renders(src, dst, opts \\ []) do
    copied = Keyword.get_lazy(opts, :copied, fn -> Enum.map(Scene.load(src).objects, & &1.id) end)
    stage_renders(src, dst, %{copied: copied}, opts)
  end

  defp stage_renders(src, dst, report, opts \\ []) do
    checks = Keyword.get_lazy(opts, :checks, fn -> Clay.Assembly.printability_results(src) end)

    with {:ok, real_src} <- Clay.SafePath.resolve(src.dir, "."),
         {:ok, real_dst} <- Clay.SafePath.resolve(dst.dir, ".") do
      for id <- report.copied,
          {:ok, %{"image" => image}} <- [checks[id]],
          is_binary(image),
          {:ok, from} <- [resolve_under(real_src, src.dir, image)],
          File.regular?(from, [:raw]),
          {:ok, to} <- [
            Clay.SafePath.resolve_under(real_dst, ".clay/out/adopt/#{id}.printability.png")
          ] do
        File.mkdir_p!(Path.dirname(to))
        Clay.Proposals.Files.clone_file!(from, to)
      end

      for id <- report.copied,
          suffix <- ~w(.stl .json .body.stl .body.json),
          {:ok, from} <- [
            Clay.SafePath.resolve_under(real_src, ".clay/out/objects/#{id}#{suffix}")
          ],
          File.regular?(from, [:raw]),
          {:ok, to} <- [Clay.SafePath.resolve_under(real_dst, ".clay/out/adopt/#{id}#{suffix}")] do
        File.mkdir_p!(Path.dirname(to))
        File.rm(to)
        clone_or_cp(from, to)
      end

      for id <- report.copied, do: Clay.Assembly.stage_printability_mask(src, dst, id)

      neg_dir = Path.join(real_src, ".clay/out/negative")

      case :prim_file.list_dir(neg_dir) do
        {:ok, names} ->
          for raw <- names,
              name = IO.chardata_to_string(raw),
              Path.extname(name) in ~w(.stl .json),
              {:ok, safe} <- [Clay.SafePath.resolve_under(real_src, ".clay/out/negative/#{name}")],
              {:ok, to} <- [Clay.SafePath.resolve_under(real_dst, ".clay/out/negative/#{name}")] do
            File.mkdir_p!(Path.dirname(to))
            unless File.exists?(to, [:raw]), do: clone_or_cp(safe, to)
          end

        _ ->
          :ok
      end
    end

    :ok
  end

  defp resolve_under(real_root, dir, path) do
    case Path.type(path) do
      :relative -> Clay.SafePath.resolve_under(real_root, path)
      _ -> Clay.SafePath.resolve(dir, path)
    end
  end

  defp clone_or_cp(from, to) do
    Clay.Proposals.Files.clone_file!(from, to)
  rescue
    _ -> File.cp(from, to)
  end

  defp log_copy(dst, from, ids, report, before, fingerprint) do
    entry = %{
      at: DateTime.to_iso8601(DateTime.utc_now()),
      from: from,
      objects: ids,
      removed: report.removed,
      removal_changes: report.removal_changes,
      family: report.family,
      fingerprint_before: fingerprint,
      before: before,
      after: Drafts.object_hashes(dst)
    }

    file = Project.path(dst, "drafts/copies.jsonl")

    previous =
      case :file.read_file(file, [:raw]) do
        {:ok, text} -> String.split(text, "\n", trim: true)
        _ -> []
      end

    # The drafts root is deliberately excluded from copied inputs, but this is
    # Clay's own log and is resolved separately before writing.
    case Projects.safe_path(dst, ".clay/drafts/copies.jsonl") do
      {:ok, path} ->
        File.mkdir_p!(Path.dirname(path))
        tmp = path <> ".#{System.unique_integer([:positive])}.tmp"

        File.write!(
          tmp,
          Enum.join(Enum.take(previous ++ [Jason.encode!(entry)], -200), "\n") <> "\n",
          [:raw]
        )

        File.rename!(tmp, path)

      _ ->
        :ok
    end
  end

  defp read_json(file) do
    with {:ok, text} <- :file.read_file(file, [:raw]),
         {:ok, %{} = map} <- Jason.decode(text),
         do: map,
         else: (_ -> nil)
  end
end
