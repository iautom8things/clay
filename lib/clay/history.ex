defmodule Clay.History do
  @moduledoc """
  Every version of a design, one tap from restore (docs/HISTORY.md).

  A revision is a folder `.clay/history/<nnnn>/` holding a copy of each
  `*.scad` file in the project root, main's source files and dependencies,
  `.clay/scene.json` (as `scene.json`),
  the assembly guide's `.clay/guide.json` when there is one (as `guide.json`),
  a `thumb.png` and `meta.json`. A checkpoint that matches the latest revision
  is skipped, and the newest 100 revisions are kept.
  """

  alias Clay.{Assembly, Chat, Project, Projects, Scene}

  @keep 100
  @label_length 80
  @scene ".clay/scene.json"
  @guide ".clay/guide.json"
  @default_labels %{
    "agent" => "Agent turn",
    "user" => "Saved from the phone",
    "restore" => "Before a restore"
  }

  @doc "The default number of revisions retained after a checkpoint."
  def retention_limit, do: @keep

  def dir(%Project{} = project), do: Project.path(project, "history")

  @doc """
  Saves the project's files as a new revision. `source` is `"agent"`, `"user"`
  or `"restore"`; `label` is cut to 80 characters, and a blank one gets the
  source's default. Returns `{:ok, entry}` (as in `list/1`), `:unchanged` when
  the files match the latest revision, or `{:error, msg}`.

  The thumbnail is `.clay/out/views.png` when it shows these files. When it's
  older than them or than a rendered object (the agent's tools render without
  drawing it), a background task draws one: from the live project while its
  files still match, else from the revision's own files in a scratch copy.
  """
  @spec checkpoint(Project.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | :unchanged | {:error, String.t()}
  def checkpoint(%Project{} = project, label, source),
    do: project |> save(label, source) |> nonempty()

  @doc "The current revision inputs and their hash, kept until the turn ends."
  def snapshot(%Project{} = project) do
    files = current(project)
    %{files: files, hash: hash(files)}
  end

  @doc "Saves a changed turn with its starting state immediately before its revision."
  def checkpoint_turn(%Project{} = project, baseline, label) do
    locked(project, fn ->
      if fingerprint(project) == baseline.hash do
        :unchanged
      else
        with :ok <- save_baseline(project, baseline) do
          project |> store(label, "agent") |> saved(project) |> nonempty()
        end
      end
    end)
  end

  defp save_baseline(project, baseline) do
    cond do
      baseline.files == [] ->
        :ok

      match?(%{"hash" => hash} when hash == baseline.hash, meta(project, latest(project))) ->
        :ok

      true ->
        case write(project, baseline.files, baseline.hash, "Before this turn", "agent",
               before: true
             )
             |> saved(project) do
          {:ok, _} -> :ok
          error -> error
        end
    end
  end

  @doc """
  Runs `fun.(save)` holding the lock checkpoints and restores take turns on, and
  returns what it returns. `save.(label)` is `checkpoint/3` with `source`, without
  taking the lock again: a nested `:global.trans` on the same id would release it
  when the inner call returns. A cut's Apply saves its Before and After revisions
  this way around the scene change. `:keep` overrides the retained revision count
  for these saves; it defaults to `retention_limit/0`.
  """
  @spec hold(Project.t(), String.t(), ((String.t() | nil -> term()) -> result)) :: result
        when result: term()
  def hold(%Project{} = project, source, fun, opts \\ [])
      when is_map_key(@default_labels, source) and is_function(fun, 1) do
    locked(project, fn ->
      fun.(fn label -> project |> store(label, source, opts) |> saved(project) |> nonempty() end)
    end)
  end

  defp save(project, label, source) when is_map_key(@default_labels, source),
    do: project |> locked(fn -> store(project, label, source) end) |> saved(project)

  defp save(_project, _label, source),
    do: {:error, "source must be agent, user or restore, not #{inspect(source)}"}

  defp store(project, label, source, opts \\ []) do
    files = current(project)
    hash = hash(files)

    cond do
      files == [] and not Keyword.get(opts, :allow_empty, false) -> :empty
      match?(%{"hash" => ^hash}, meta(project, latest(project))) -> :unchanged
      true -> write(project, files, hash, label(label, source), source, opts)
    end
  end

  defp saved({:ok, meta}, project) do
    Chat.broadcast(Clay.Project.key(project), {:history, :changed})
    {:ok, entry(project, meta)}
  end

  defp saved(other, _project), do: other

  defp nonempty(:empty),
    do: {:error, "nothing to save: the project has no .scad files and no scene"}

  defp nonempty(other), do: other

  defp write(project, files, hash, label, source, opts) do
    n = (latest(project) || 0) + 1
    tmp = Path.join(dir(project), ".tmp-#{System.unique_integer([:positive])}")
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    names = Enum.map(files, &elem(&1, 0))

    meta = %{
      "n" => n,
      "at" => at,
      "label" => label,
      "source" => source,
      "files" => names,
      "hash" => hash
    }

    thumb? = opts[:before] != true and fresh_views?(project, names)

    with :ok <- safe_history(project),
         :ok <- clean(project),
         :ok <- File.mkdir_p(tmp),
         :ok <-
           each(files, fn {rel, content} -> save_input(project, tmp, rel, content) end),
         :ok <-
           if(thumb?,
             do: File.cp(Project.views_png(project), Path.join(tmp, "thumb.png")),
             else: :ok
           ),
         :ok <-
           File.write(Path.join(tmp, "meta.json"), Jason.encode_to_iodata!(meta, pretty: true)),
         :ok <- File.rename(tmp, revision_dir(project, n)) do
      prune(project, Keyword.get(opts, :keep, retention_limit()))

      if Application.get_env(:clay, :history_thumbnails, true) and not thumb? and
           not is_nil(Assembly.manifest(project)),
         do: draw_thumb(project, meta)

      {:ok, meta}
    else
      {:error, reason} ->
        Clay.SafePath.rm_rf(tmp)
        {:error, "can't save revision ##{n}: #{:file.format_error(reason)}"}
    end
  end

  # Whether views.png was drawn after every saved file and every rendered
  # object's STL last changed. A fit check or a cached render rewrites the
  # manifest, not the geometry, so neither makes it stale. mtimes are whole
  # seconds, so the same second counts as after: an edit right after a look
  # must not keep the old picture.
  defp fresh_views?(project, names) do
    case mtime(Project.views_png(project)) do
      nil ->
        false

      drawn ->
        Path.wildcard(Project.path(project, "out/objects/*.stl"))
        |> Enum.concat(Enum.map(names, &Path.join(project.dir, &1)))
        |> Enum.all?(&((mtime(&1) || 0) < drawn))
    end
  end

  @doc """
  Waits up to `timeout` for the pictures still drawing in the background under
  `Clay.ThumbSup`, then for replay recording to catch up. Those are revision
  thumbnails, project cards and the views.png the project page draws after its
  render. Call it before deleting a project: OpenSCAD aborts, with a crash
  dialog, when the folder it renders in disappears, and a late picture or cue
  would write into the folder. The hosted worker calls it before packing a
  checkpoint, then `stop_thumbnails/0`.
  """
  def settle(timeout \\ to_timeout(second: 30)) do
    deadline = System.monotonic_time(:millisecond) + timeout

    for pid <- Task.Supervisor.children(Clay.ThumbSup) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> Process.demonitor(ref, [:flush])
      end
    end

    Clay.Studio.ReelWriter.settle(max(deadline - System.monotonic_time(:millisecond), 0))
    :ok
  end

  @doc """
  Stops every thumbnail still drawing. Only the hosted worker, whose one
  project is about to be packed, calls it: on control it would also stop
  other projects' card renders (`Clay.Thumbnails`).
  """
  def stop_thumbnails do
    for pid <- Task.Supervisor.children(Clay.ThumbSup),
        do: Task.Supervisor.terminate_child(Clay.ThumbSup, pid)

    :ok
  end

  defp draw_thumb(project, meta) do
    Task.Supervisor.start_child(Clay.ThumbSup, fn ->
      with :moved_on <- live_thumb(project, meta), do: scratch_thumb(project, meta)
    end)
  end

  # Renders what changed (mostly cached) and draws views.png, while the files
  # are still the revision's.
  defp live_thumb(project, meta) do
    if hash(current(project)) == meta["hash"] do
      before = Assembly.manifest(project)
      Assembly.render(project, views: false, broadcast: false)
      now = Assembly.manifest(project)

      if now && (before || %{})["objects"] != now["objects"],
        do: Chat.broadcast(Clay.Project.key(project), {:viewer, :scene, now})

      with {:ok, png} <- Assembly.look(project, out: Project.views_png(project)) do
        if hash(current(project)) == meta["hash"],
          do: attach_thumb(project, meta, png),
          else: :moved_on
      end
    else
      :moved_on
    end
  end

  # An edit landed first (the one a "Before edits" revision saves the state
  # before), so the revision's own files render in a scratch copy.
  defp scratch_thumb(project, meta) do
    rev = revision_dir(project, meta["n"])
    work = Project.path(project, "out/thumbs/work_#{System.unique_integer([:positive])}")

    files =
      for rel <- meta["files"],
          rel != @guide and valid_input?(rel),
          {:ok, source} <- [Projects.safe_path(project, Path.join(rev, stored(rel)))],
          {:ok, content} <- [File.read(source)],
          do: {rel, content}

    # The scratch copy is written before any render checks its folders.
    copied =
      with :ok <- Assembly.inside(project, work) do
        try do
          scratch = Projects.scratch(project, work, files)
          Assembly.render(scratch, views: false, broadcast: false)

          with {:ok, png} <- Assembly.look(scratch, out: Path.join(work, "thumb.png")),
               do: put_thumb(project, rev, png)
        after
          Clay.SafePath.rm_rf(work)
        end
      end

    if copied == :ok, do: Chat.broadcast(Clay.Project.key(project), {:history, :changed})
  end

  defp attach_thumb(project, meta, png) do
    with :ok <- put_thumb(project, revision_dir(project, meta["n"]), png) do
      Chat.broadcast(Clay.Project.key(project), {:history, :changed})
    end
  end

  # An agent can predict the next revision's number and plant thumb.png as a
  # link while the picture draws. File.cp writes through that link, so the
  # picture goes beside it and a rename replaces the link.
  defp put_thumb(project, rev, png) do
    tmp = Path.join(rev, ".thumb.#{System.unique_integer([:positive])}.tmp")

    with :ok <- Assembly.inside(project, rev),
         {:ok, bytes} <- File.read(png),
         :ok <- File.write(tmp, bytes, [:raw, :exclusive]) do
      with {:error, _} = error <- File.rename(tmp, Path.join(rev, "thumb.png")) do
        File.rm(tmp)
        error
      end
    end
  end

  @doc """
  The hash a revision of the current files would get. Equal fingerprints mean
  nothing a revision saves has changed: `Clay.Agent` compares the one taken
  when a turn starts with the one at its end.
  """
  @spec fingerprint(Project.t()) :: String.t()
  def fingerprint(%Project{} = project), do: hash(current(project))

  @doc "Revisions, newest first: each `meta.json` plus `\"thumb_url\"` (nil without a thumbnail)."
  @spec list(Project.t()) :: [map()]
  def list(%Project{} = project) do
    for n <- Enum.reverse(revisions(project)),
        %{} = meta <- [meta(project, n)],
        do: entry(project, meta)
  end

  @doc """
  Paginated newest-first revision list that reads only `limit` `meta.json` files
  instead of walking the entire history directory.
  """
  @spec list_page(Project.t(), pos_integer(), non_neg_integer()) :: %{
          entries: [map()],
          total: non_neg_integer(),
          has_more?: boolean()
        }
  def list_page(%Project{} = project, limit \\ 25, offset \\ 0)
      when is_integer(limit) and limit > 0 and is_integer(offset) and offset >= 0 do
    all = Enum.reverse(revisions(project))
    total = length(all)
    slice = Enum.slice(all, offset, limit)

    entries =
      for n <- slice,
          %{} = meta <- [meta(project, n)],
          do: entry(project, meta)

    %{
      entries: entries,
      total: total,
      has_more?: offset + length(slice) < total
    }
  end

  @doc "Revision `n` as in `list/1`, or nil."
  @spec get(Project.t(), integer() | String.t()) :: map() | nil
  def get(%Project{} = project, n) do
    with n when is_integer(n) <- number(n),
         %{} = meta <- meta(project, n),
         do: entry(project, meta),
         else: (_ -> nil)
  end

  @doc "Whether the latest restore went to this revision after the given time, even if it was edited later."
  def restored_to?(%Project{} = project, n, %DateTime{} = since) do
    with {:ok, file} <- Projects.safe_path(project, ".clay/history/restored.json"),
         {:ok, json} <- File.read(file),
         {:ok, %{"n" => ^n, "at" => at}} when is_binary(at) <- Jason.decode(json),
         {:ok, restored, _} <- DateTime.from_iso8601(at) do
      DateTime.compare(restored, since) == :gt
    else
      _ -> false
    end
  end

  def restored_to?(_project, _n, _since), do: false

  @doc "Reads a saved design's input bytes without restoring it or creating a revision."
  def revision_files(%Project{} = project, n) do
    with %{} = meta <-
           get(project, n) || {:error, "The design saved before this pick is no longer available"} do
      Enum.reduce_while(meta["files"], {:ok, %{}}, fn rel, {:ok, files} ->
        with true <- valid_input?(rel),
             {:ok, file} <-
               Projects.safe_path(
                 project,
                 Path.join(revision_dir(project, meta["n"]), stored(rel))
               ),
             {:ok, bytes} <- File.read(file) do
          {:cont, {:ok, Map.put(files, rel, bytes)}}
        else
          _ -> {:halt, {:error, "Could not read the design saved before this pick"}}
        end
      end)
    end
  end

  @doc "The immutable input files in a saved revision, keyed by their project-relative names."
  @spec files(Project.t(), integer() | String.t()) :: {:ok, map()} | {:error, String.t()}
  def files(%Project{} = project, n) do
    with %{} = meta <-
           get(project, n) ||
             {:error, "The comparison's starting revision is no longer available."},
         true <- is_list(meta["files"]),
         rev = revision_dir(project, meta["n"]),
         :ok <- each(meta["files"], &validate_input(project, rev, &1)) do
      {:ok, Map.new(meta["files"], &{&1, Path.join(rev, stored(&1))})}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "The comparison's starting revision has no file list."}
    end
  end

  @doc """
  Puts revision `n` back. First it checkpoints the current files (source
  `"restore"`, "Before restoring #n"), then copies the revision's files in,
  removes root `*.scad` files, a `scene.json` and a `guide.json` the revision doesn't have,
  and renders. Returns `{:ok, entry}` of revision `n`, plus `"before"`: the
  revision holding the replaced state, which is what an undo restores, and
  `"render_error"` when the restored files don't render. The supervised restore
  finishes even if its caller exits after admission. A project admits one restore
  through rendering. It refuses if Main changes while waiting to write.
  """
  @spec restore(Project.t(), integer() | String.t()) :: {:ok, map()} | {:error, String.t()}
  def restore(%Project{} = project, n) do
    with %Task{} = task <- admit_restore(project, n) do
      Task.await(task, :infinity)
    end
  end

  defp admit_restore(project, n) do
    admission = {{__MODULE__, :restore, project.dir}, make_ref()}

    if :global.set_lock(admission, [node()], 0) do
      try do
        expected = {fingerprint(project), latest(project)}
        locked(project, fn -> start_restore(project, n, expected, admission) end)
      after
        :global.del_lock(admission, [node()])
      end
    else
      restore_busy()
    end
  end

  # Claim before waiting for History, but detach only after that wait. Caller
  # loss while waiting still abandons the request without writing Main.
  defp start_restore(project, n, expected, admission) do
    caller = self()

    task =
      Task.Supervisor.async_nolink(Clay.TaskSup, fn ->
        # Join the same claim before its caller releases it. Each process is
        # a lock holder, so caller death cannot release the task's admission.
        if :global.set_lock(admission, [node()], 0) do
          send(caller, {:restore_admitted, admission})

          try do
            restore_revision(project, n, expected)
          after
            :global.del_lock(admission, [node()])
          end
        else
          restore_busy()
        end
      end)

    receive do
      {:restore_admitted, ^admission} -> task
      {:DOWN, ref, :process, _pid, reason} when ref == task.ref -> exit(reason)
    end
  end

  defp restore_busy,
    do: {:error, "A restore is already running for this project. Try again when it finishes."}

  defp restore_revision(project, n, expected) do
    Clay.CutPlan.Inspections.with_mutation({:project, project}, fn ->
      result =
        locked(project, fn ->
          Scene.hold(project, fn replace_scene ->
            with true <- expected == {fingerprint(project), latest(project)},
                 %{} = meta <- get(project, n) || {:error, "no revision ##{n}"},
                 {:ok, before} <- before_restore(project, meta["n"]),
                 :ok <- restore_inputs(project, meta, before, replace_scene) do
              {:ok, Map.put(meta, "before", before)}
            else
              false ->
                {:error,
                 "Main changed after you asked to restore. Your design is unchanged. Try again."}

              error ->
                error
            end
          end)
        end)

      with {:ok, meta} <- result do
        Chat.broadcast(Clay.Project.key(project), {:history, :changed})
        Chat.broadcast(Clay.Project.key(project), {:project, :changed})

        case Assembly.render(project) do
          {:ok, _} -> {:ok, meta}
          {:error, failed} -> {:ok, Map.put(meta, "render_error", render_error(failed))}
        end
      end
    end)
  end

  defp restore_inputs(project, meta, before, replace_scene) do
    with :ok <- safe_history(project),
         {:ok, target} <- Projects.safe_path(project, ".clay/history/restored.json") do
      tmp = Path.join(dir(project), ".tmp-restore-#{Ecto.UUID.generate()}")
      record = %{"n" => meta["n"], "at" => DateTime.to_iso8601(DateTime.utc_now())}

      try do
        with :ok <- File.write(tmp, Jason.encode_to_iodata!(record)),
             :ok <- put_back(project, meta, replace_scene) do
          case File.rename(tmp, target) do
            :ok ->
              :ok

            {:error, _} ->
              case put_back(project, get(project, before), replace_scene) do
                :ok ->
                  {:error, "History could not record the restore. Your design was put back."}

                _ ->
                  {:error,
                   "History could not finish the restore or put your design back. Open History to recover it."}
              end
          end
        else
          {:error, message} when is_binary(message) ->
            {:error, message}

          {:error, _} ->
            {:error, "History could not record the restore. Your design is unchanged."}
        end
      after
        File.rm(tmp)
      end
    else
      _ ->
        {:error, "History's restore record could not be opened safely. Your design is unchanged."}
    end
  end

  defp before_restore(project, n) do
    case project |> store("Before restoring ##{n}", "restore") |> saved(project) do
      {:ok, before} ->
        {:ok, before["n"]}

      :unchanged ->
        {:ok, latest(project)}

      :empty ->
        {:ok, nil}

      {:error, msg} ->
        {:error, "not restoring, since the current files couldn't be saved: #{msg}"}
    end
  end

  defp put_back(project, meta, replace_scene) do
    rev = revision_dir(project, meta["n"])
    {scene, rest} = Enum.split_with(meta["files"], &(&1 == @scene))
    {guide, scads} = Enum.split_with(rest, &(&1 == @guide))

    with :ok <- each(scads, &validate_input(project, rev, &1)),
         :ok <-
           each(scads, fn name ->
             {:ok, from} = Projects.safe_path(project, Path.join(rev, stored(name)))
             {:ok, to} = Projects.safe_path(project, name)
             copy_in(from, to)
           end),
         :ok <- put_scene(project, rev, scene != [], replace_scene),
         :ok <- put_guide(project, rev, guide != []) do
      for path <- Path.wildcard(Path.join(project.dir, "*.scad")),
          Path.basename(path) not in scads,
          do: File.rm(path)

      :ok
    end
  end

  defp valid_input?(name) when is_binary(name) do
    parts = Path.split(name)

    Path.type(name) == :relative and name != "" and
      not Enum.any?(parts, &(&1 in [".", ".."])) and
      case parts do
        [".clay", area | _] ->
          area in ~w(scene.json guide.json objects plugins context media frames traces out) or
            String.starts_with?(area, ["reference.", "analysis"])

        ["." <> _ | _] ->
          false

        _ ->
          true
      end
  end

  defp valid_input?(_), do: false

  defp validate_input(project, rev, name) do
    with true <- valid_input?(name),
         {:ok, from} <- Projects.safe_path(project, Path.join(rev, stored(name))),
         true <- File.regular?(from),
         {:ok, _} <- Projects.safe_path(project, name) do
      :ok
    else
      _ -> {:error, "the revision lists a file outside the project root: #{inspect(name)}"}
    end
  end

  defp safe_history(project) do
    case Projects.safe_path(project, dir(project)) do
      {:ok, _} -> :ok
      :error -> {:error, :einval}
    end
  end

  # meta.json is a file on disk; never follow it out of the project root.
  defp root_scad(name) do
    if Path.basename(name) == name and String.ends_with?(name, ".scad"),
      do: :ok,
      else: {:error, "the revision lists a file outside the project root: #{name}"}
  end

  defp copy_in(from, to) do
    tmp = "#{to}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(to)),
         :ok <- File.cp(from, tmp),
         :ok <- File.rename(tmp, to) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, "can't restore #{Path.basename(to)}: #{:file.format_error(reason)}"}
    end
  end

  defp put_scene(_project, _rev, false, replace_scene), do: replace_scene.(nil)

  defp put_scene(_project, rev, true, replace_scene) do
    case File.read(Path.join(rev, stored(@scene))) do
      {:ok, json} -> replace_scene.(json)
      {:error, reason} -> {:error, "can't read the saved scene: #{:file.format_error(reason)}"}
    end
  end

  defp put_guide(project, _rev, false) do
    File.rm(Path.join(project.dir, @guide))
    :ok
  end

  defp put_guide(project, rev, true),
    do: copy_in(Path.join(rev, stored(@guide)), Path.join(project.dir, @guide))

  defp render_error(failed) when is_map(failed),
    do: Enum.map_join(failed, "\n\n", fn {id, log} -> "#{id}: #{log}" end)

  @doc """
  A unified diff from revision `n` (`-` lines) to the current files (`+`
  lines), for the agent.
  """
  @spec diff(Project.t(), integer() | String.t()) :: String.t()
  def diff(%Project{} = project, n) do
    case get(project, n) do
      nil ->
        "No revision ##{n}."

      meta ->
        rev = revision_dir(project, meta["n"])
        now = Enum.map(current(project), &elem(&1, 0))

        (meta["files"] ++ now)
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.map(&diff_file(project, rev, meta["n"], &1))
        |> Enum.reject(&(&1 == ""))
        |> case do
          [] -> "Revision ##{meta["n"]} matches the current files."
          diffs -> Enum.join(diffs)
        end
    end
  end

  # A file missing on one side (`-N`) diffs as empty.
  defp diff_file(project, rev, n, rel) do
    args = ["-u", "-N", "--label", "##{n}/#{rel}", "--label", "now/#{rel}"]

    case Clay.Process.cmd(
           "diff",
           args ++ [Path.join(rev, stored(rel)), Path.join(project.dir, rel)],
           stderr_to_stdout: true
         ) do
      {out, status} when status in [0, 1] -> out
      {out, _} -> "can't diff #{rel}: #{out}"
    end
  end

  @doc """
  The label of an agent revision: the first sentence of its reply, without
  Markdown, at most 80 characters.
  """
  @spec first_sentence(String.t() | nil) :: String.t()
  def first_sentence(reply) when is_binary(reply) do
    line =
      reply
      |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/u, "\\1")
      |> String.replace(~r/\*+|`+/u, "")
      |> String.split("\n")
      |> Enum.map(&String.replace(&1, ~r/\A\s*(?:(?:#+|>|[-+•]|\d+[.)])\s+)?/u, ""))
      |> Enum.map(&String.trim/1)
      |> Enum.find("", &(&1 != ""))

    case Regex.run(~r/\A.+?[.!?](?=\s|\z)/u, line) do
      [sentence] -> cut(sentence)
      nil -> cut(line)
    end
  end

  def first_sentence(_), do: ""

  defp label(label, source) do
    text = if is_binary(label), do: String.replace(label, ~r/\s+/u, " "), else: ""
    if String.trim(text) == "", do: @default_labels[source], else: cut(text)
  end

  # At most 80 characters, ending at a word when that doesn't lose too much.
  defp cut(text) do
    text = String.trim(text)

    if String.length(text) <= @label_length do
      text
    else
      head = String.slice(text, 0, @label_length - 1)

      words =
        case Regex.run(~r/\A(.*\S)\s+\S*\z/su, head) do
          [_, words] -> words
          nil -> head
        end

      if(String.length(words) >= div(@label_length, 2), do: words, else: head) <> "…"
    end
  end

  ## Files

  # Root files keep their order and keys. Referenced inputs join them before the scene.
  defp current(project) do
    scads = project.dir |> Path.join("*.scad") |> Path.wildcard() |> Enum.filter(&File.regular?/1)
    names = scads |> Enum.map(&Path.basename/1) |> Enum.sort()

    inputs =
      if Clay.Hosted.enabled?() do
        []
      else
        Clay.Workpad.Drafts.main_files(project)
        |> Enum.reject(&(&1 in names or &1 in [@scene, @guide]))
      end

    names = names ++ Enum.filter(inputs, &valid_input?/1)
    names = if File.regular?(Scene.path(project)), do: names ++ [@scene], else: names
    names = if File.regular?(Path.join(project.dir, @guide)), do: names ++ [@guide], else: names

    for name <- names,
        {:ok, file} <- [Projects.safe_path(project, name)],
        {:ok, content} <- [File.read(file)],
        do: {name, content}
  end

  defp save_input(project, tmp, rel, content) do
    to = Path.join(tmp, stored(rel))
    previous = latest(project)
    from = if previous, do: Path.join(revision_dir(project, previous), stored(rel))

    with :ok <- File.mkdir_p(Path.dirname(to)) do
      # Only immutable revision files share an inode. Main's editable inputs never do.
      with false <- Clay.Hosted.enabled?(),
           true <- is_binary(from),
           {:ok, safe} <- Projects.safe_path(project, from),
           {:ok, %{type: :regular}} <- File.lstat(safe),
           {:ok, ^content} <- File.read(safe),
           :ok <- File.ln(safe, to) do
        :ok
      else
        _ -> File.write(to, content)
      end
    end
  end

  defp hash(files) do
    files
    |> Enum.map(fn {name, content} ->
      content = if name == @scene, do: Scene.hash_input(content), else: content
      [name, 0, Integer.to_string(byte_size(content)), 0, content]
    end)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp stored(@scene), do: "scene.json"
  defp stored(@guide), do: "guide.json"
  defp stored(name), do: if(root_scad(name) == :ok, do: name, else: Path.join("inputs", name))

  defp entry(project, meta) do
    thumb = Path.join(revision_dir(project, meta["n"]), "thumb.png")
    Map.put(meta, "thumb_url", Project.url(project, thumb))
  end

  defp revision_dir(project, n),
    do: Path.join(dir(project), String.pad_leading(Integer.to_string(n), 4, "0"))

  defp revisions(project) do
    case File.ls(dir(project)) do
      {:ok, names} -> names |> Enum.flat_map(&List.wrap(number(&1))) |> Enum.sort()
      {:error, _} -> []
    end
  end

  defp latest(project), do: List.last(revisions(project))

  defp meta(_project, nil), do: nil

  defp meta(project, n) do
    with {:ok, json} <- File.read(Path.join(revision_dir(project, n), "meta.json")),
         {:ok, %{"n" => ^n, "files" => files} = meta} when is_list(files) <- Jason.decode(json),
         do: meta,
         else: (_ -> nil)
  end

  defp number(n) when is_integer(n) and n > 0, do: n

  defp number(s) when is_binary(s) do
    case Integer.parse(String.trim_leading(s, "#")) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp number(_), do: nil

  defp prune(project, keep) do
    project
    |> revisions()
    |> Enum.reverse()
    |> Enum.drop(keep)
    |> Enum.each(&Clay.SafePath.rm_rf(revision_dir(project, &1)))
  end

  # Revisions a crash left half-written.
  defp clean(project) do
    project
    |> dir()
    |> Path.join(".tmp-*")
    |> Path.wildcard(match_dot: true)
    |> Enum.each(&Clay.SafePath.rm_rf/1)

    :ok
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _} -> nil
    end
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Checkpoints and restores of one project take turns.
  defp locked(project, fun), do: :global.trans({{__MODULE__, project.dir}, self()}, fun, [node()])
end
