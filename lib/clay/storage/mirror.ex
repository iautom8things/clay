defmodule Clay.Storage.Mirror do
  @moduledoc """
  Control's read-only mirror of a hosted project's promoted checkpoint.

  After version 0 the promoted checkpoint is a hosted project's only source of
  truth: the worker renders, saves revisions and draws the card at the end of
  each turn (`Clay.Runner.Settle`), and control never edits or renders the
  project. This job copies an allowlist of the checkpoint's files, read in
  memory with `Clay.Storage.CheckpointReader`, into the project's directory,
  which the viewer, the inspector, the history sheet, downloads and project
  cards keep reading as they do locally.

  It runs on the `mirror` queue, one at a time and for two minutes at most.
  `Clay.Runner.Promotion` enqueues it in the promotion's transaction, unique
  per project only while waiting, so a promotion that commits while a run
  executes queues the next. A hosted project page whose mirror is behind
  enqueues it on mount unless a run is waiting, running or retrying. A run
  reads the project's current version, not its args, and does nothing at
  version 0 or when `.clay/mirror.json` already has it.

  The checkpoint must be at most 100 MB and match its SHA-256. Kept, by
  priority, each under its own cap, 64 MiB and 4,096 files in all, the rest
  skipped and counted in `mirror.json`, which lists the first 100:

    1. `*.scad` outside `.clay`, at most three folders deep, 1 MiB each
       (`Clay.Scad.params/1` reads them)
    2. top-level `.clay/*.json` but `project.json` and `mirror.json`, 1 MiB
    3. `.clay/history/<n>/` files as `Clay.History` names them, 4 MiB, but
       `meta.json`, 4 KiB
    4. `.clay/out/scene.json`, 1 MiB, and `.clay/out/card.png`, 4 MiB
    5. `.clay/out/objects/*.stl` and `.clay/out/negative/*.stl`, but a killed
       render's `*.tmp.stl` and a carved part's uncut `*.body.stl` and
       `*.holes.stl`, which no page reads, 16 MiB

  The kept files sit in at most 256 folders, `.clay` among them, and a file
  past that, in the same order, is skipped and listed. Real projects need
  fewer: a revision takes one, History keeps 100, and the 136 local
  projects need at most 71. So a full mirror holds at most 4,096 files and
  256 folders, whatever the archive holds.

  Control's own files are never touched: `.clay/project.json` (it holds the
  allowance pause), `.clay/media/`, `.clay/chat.jsonl` and `mirror.json`.
  The worker wrote the manifest and the revisions' `meta.json`, so they are
  kept only in the shape the pages read. The manifest's URLs are rebuilt for
  this project, and one that doesn't name a mirrored file becomes nil. Every
  open project page decodes and keeps the manifest, so it stays at most
  1 MiB rebuilt too, sized as if every URL named a written file; one past
  that is skipped and listed. Each mount decodes every `meta.json`, and the
  history sheet keeps them, hence their 4 KiB.

  Files are written under a share lock on the project's row, so an erasure
  waits for them or has already removed the row, and never into a project
  folder that is gone. A stale file where this version has a folder, or a
  folder of stale files where it has a file, goes first. Then each file is
  written to a new temporary name beside it and renamed over it, files of
  the mirrored kinds that this version lacks are deleted with the folders
  they leave empty, and `mirror.json` goes last. A version without a
  manifest (its settle was cut) posts a chat status saying so, once, and one
  whose manifest was skipped because it didn't fit says the version is too
  big to show.

  A checkpoint that is too large, doesn't match or can't be read leaves the
  old mirror and posts one chat status for that version, which is never
  tried again. So does a run still going after two minutes, its GET
  included, which is killed: the files it already renamed in stay beside the
  old manifest and marker, so a source or a revision can be a version ahead
  of the viewer until the next version's run. A file this directory can't
  hold, such as a name too long here or a folder of control's in its way, is
  skipped and listed. A GET that fails, or a write the disk or the system
  failed, is retried, five attempts in all.

  All mirrors share one disk budget, `config :clay, :mirror_budget`, 10 GiB
  by default, and `Clay.Storage.MirrorRecord` holds what each one charges.
  A mirror charges its files on disk, `mirror.json` and a stopped run's
  temporary files among them, at their size in 4 KiB blocks and at least
  16 KiB, and each folder they sit in 16 KiB: mkfs.ext4's bytes per inode,
  so the budget bounds inodes as it does blocks. Before writing, a run sets
  its row to what is on disk now, the old mirror and any files a stopped
  attempt left, plus the most this version can add, so failed attempts
  don't stack. Then it evicts other mirrors until all of them fit: first
  those past their account's share (the budget split evenly among the
  accounts holding a mirror, or the account's most recently opened mirror
  when that is bigger), furthest past first, so each comes from the
  account holding the most; then the rest, least recently opened (by
  `ensure/1`, or mirrored) first. The run's own mirror counts toward its
  account's share as what the write leaves, its reservation alone. After
  the write, the row holds what is on disk. Hosted `Clay.Projects.create/2`
  caps how many projects, and so mirrors, an account has. Eviction runs
  under the evicted project's share lock. It first replaces the marker
  with `{"evicted": version}`, keeping a refused version refused, then
  deletes the mirrored kinds with the folders they leave empty, and leaves
  control's files. Opening the project then mirrors it again, and the
  version it held posts no status a second time.
  """

  use Oban.Worker,
    queue: :mirror,
    max_attempts: 5,
    unique: [keys: [:project_id], states: [:available, :scheduled], period: :infinity]

  import Ecto.Query
  require Logger

  alias Clay.{Chat, Downloads, Project, Projects, Repo, Storage, Thumbnails}
  alias Clay.Projects.Record
  alias Clay.Storage.{Checkpoint, CheckpointReader, Checkpoints, MirrorRecord}

  @kib 1024
  @mib 1024 * @kib
  @max_checkpoint 100_000_000
  @max_kept 64 * @mib
  @max_files 4096
  @max_depth 3
  @max_folders 256
  @block 4 * @kib
  @inode 16 * @kib
  @budget 10 * 1024 * @mib
  @manifest ".clay/out/scene.json"
  @max_manifest @mib
  @marker ".clay/mirror.json"
  @listed 100
  @tmp ".mirror-"
  @undrawn "Clay didn't finish drawing this version. Ask Clay to draw it again."
  @too_big "This version is too big to show here. It's saved, so ask Clay to keep going."
  # Errors of the disk or the system, which a retry can fix. Any other is the
  # file's own and skips it.
  @transient ~w(eagain ebusy edquot eintr eio emfile enfile enomem enospc)a

  @doc "Queues a mirror run for the project. Call it inside the promotion's transaction."
  @spec enqueue(Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(project_id, opts \\ []),
    do: %{project_id: project_id} |> new(opts) |> Oban.insert()

  @doc """
  Marks the project's mirror opened, so it is evicted after the others, and
  queues a run when the mirror is behind its promoted version, or was
  evicted, and no run is waiting, running or retrying: a run reads the
  current version, and a promotion queues its own.
  """
  @spec ensure(Project.t()) :: :ok
  def ensure(%Project{id: id} = project) when is_binary(id) do
    version = Repo.one(from p in Record, where: p.id == ^id, select: p.storage_version)

    Repo.update_all(from(m in MirrorRecord, where: m.project_id == ^id),
      set: [opened_at: DateTime.utc_now()]
    )

    if behind?(marker(project), version), do: enqueue(id, unique: [states: :incomplete])
    :ok
  end

  def ensure(_project), do: :ok

  @doc "Whether the project's directory holds a promoted version, not control's version 0."
  @spec mirrored?(Project.t()) :: boolean()
  def mirrored?(%Project{} = project), do: is_integer(marker(project)["version"])

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => id}}) do
    with %Record{} = record <- Repo.get(Record, id),
         project = project(record),
         marker = marker(project),
         true <- behind?(marker, record.storage_version) do
      case run(project, record) do
        :ok ->
          :ok

        {:refused, reason} ->
          locked(record, fn -> refuse(project, record.storage_version, marker, reason) end)

        {:retry, reason} ->
          Logger.warning(%{event: :mirror_retry, project_id: id, reason: inspect(reason)})
          {:error, reason}
      end
    else
      _ -> :ok
    end
  end

  # A backstop for the refusal itself; `run/2` holds the mirror to its deadline.
  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 3)

  defp behind?(marker, version),
    do:
      is_integer(version) and version > 0 and marker["version"] != version and
        marker["failed"] != version

  # The caps bound a run to seconds. One past the deadline would take as long
  # again, holding the one mirror queue from every tenant, so it is killed and
  # refused, never retried.
  defp run(project, record) do
    task = Task.Supervisor.async_nolink(Clay.TaskSup, fn -> mirror(project, record) end)
    deadline = Application.get_env(:clay, :mirror_deadline, to_timeout(minute: 2))

    case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:retry, reason}
      nil -> {:refused, :timeout}
    end
  end

  defp mirror(project, record) do
    %Record{storage_version: version, checkpoint_sha256: sha} = record
    key = Checkpoints.checkpoint_key(record.id, sha)

    with {:ok, size} <- size(record, key),
         true <- size <= @max_checkpoint || {:refused, :checkpoint_too_large},
         {:ok, data} <- get(key),
         true <- byte_size(data) <= @max_checkpoint || {:refused, :checkpoint_too_large},
         true <- Storage.sha256(data) == sha || {:refused, :object_mismatch},
         {:ok, read} <- read(data),
         plan = plan(read, project, version),
         :ok <- reserve(project, reservation(plan, version, sha)) do
      locked(record, fn ->
        Clay.History.hold(project, "agent", fn _save ->
          Clay.Scene.hold(project, fn _replace -> write(project, plan, version, sha) end)
        end)
      end)
    end
  end

  # Read again under the lock: a newer version has its own run queued.
  defp locked(%Record{storage_version: version, checkpoint_sha256: sha} = record, fun) do
    share_locked(record.id, fn
      %Record{storage_version: ^version, checkpoint_sha256: ^sha} -> fun.()
      _current -> :ok
    end)
  end

  # `fun` gets the project's row, or nil once it is gone, under a share lock:
  # an erasure (`Clay.Retention.purge/2`) locks it to update, so it waits for
  # these writes or has already deleted it.
  defp share_locked(id, fun) do
    {:ok, result} =
      Repo.transact(
        fn -> {:ok, fun.(Repo.one(from p in Record, where: p.id == ^id, lock: "FOR SHARE"))} end,
        timeout: to_timeout(minute: 1)
      )

    result
  end

  defp size(record, key) do
    case Repo.one(
           from c in Checkpoint,
             where: c.project_id == ^record.id and c.version == ^record.storage_version,
             select: c.size
         ) do
      size when is_integer(size) -> {:ok, size}
      nil -> with {:ok, %{size: size}} <- storage(:head, key), do: {:ok, size}
    end
  end

  defp get(key), do: storage(:get, key)

  defp storage(operation, key) do
    case Storage.call(Storage.backend(), operation, [key]) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:retry, reason}
    end
  end

  defp read(data) do
    case CheckpointReader.read(data, &keep/1,
           max_kept: @max_kept,
           max_files: @max_files,
           oversize: :skip
         ) do
      {:ok, read} -> {:ok, read}
      {:error, reason} -> {:refused, reason}
    end
  end

  # The keep set, as `{cap, rank}`: a lower rank is kept first. A source is
  # at most three folders deep.
  defp keep(".clay/" <> rel), do: keep_clay(String.split(rel, "/"))

  defp keep(path),
    do:
      String.ends_with?(path, ".scad") and length(String.split(path, "/")) <= @max_depth + 1 and
        {@mib, 1}

  defp keep_clay([name]),
    do:
      String.ends_with?(name, ".json") and name not in ~w(project.json mirror.json) and {@mib, 2}

  defp keep_clay(["history", n, "meta.json"]), do: revision?(n, "meta.json") and {4 * @kib, 3}
  defp keep_clay(["history", n, name]), do: revision?(n, name) and {4 * @mib, 3}
  defp keep_clay(["out", "scene.json"]), do: {@max_manifest, 4}
  defp keep_clay(["out", "card.png"]), do: {4 * @mib, 4}
  defp keep_clay(["out", "objects", name]), do: stl(name)
  defp keep_clay(["out", "negative", name]), do: stl(name)
  defp keep_clay(_segments), do: false

  # A revision's folder is its number; it holds the root's sources, the
  # scene, the guide, the thumbnail and meta.json.
  defp revision?(n, name),
    do:
      n =~ ~r/\A\d{1,9}\z/ and
        (name in ~w(meta.json thumb.png scene.json guide.json) or String.ends_with?(name, ".scad"))

  # A render that was killed leaves its `<id>.stl.<n>.tmp.stl` behind. A part
  # with volumes keeps its uncut body for the worker's next render.
  defp stl(name),
    do:
      String.ends_with?(name, ".stl") and
        not String.ends_with?(name, ~w(.tmp.stl .body.stl .holes.stl)) and {16 * @mib, 5}

  ## Writing

  # The bodies to write, the files skipped so far, and the most the manifest
  # can take once rebuilt: nil when none will be written.
  defp plan(%{bodies: bodies, skipped: skipped}, project, version) do
    {bodies, bad} = Map.split_with(bodies, fn {rel, body} -> meta?(rel, body) end)
    {bodies, crowded} = within_folders(bodies)
    {bodies, big, size} = within_manifest_cap(bodies, project, version)
    %{bodies: bodies, skipped: Map.keys(bad) ++ crowded ++ big ++ skipped, manifest_size: size}
  end

  defp write(project, %{bodies: bodies, skipped: skipped}, version, sha) do
    # Mirrored before it was evicted, so its chat status is already posted.
    again? = marker(project)["evicted"] == version
    # Skipped before the write only when the version doesn't fit: past the
    # manifest's cap, as archived or rebuilt, or past the totals or folders.
    too_big? = @manifest in skipped
    {json, bodies} = Map.pop(bodies, @manifest)

    targets = MapSet.new(if json, do: [@manifest | Map.keys(bodies)], else: Map.keys(bodies))
    existing = files(project.dir, [".clay/media"])
    done = %{written: MapSet.new(), skipped: skipped}

    with :ok <- root(project),
         :ok <- each(in_the_way(existing, targets), &rm(project, &1)),
         {:ok, done} <- put_all(project, Enum.sort(bodies), done),
         {:ok, manifest, done} <- put_manifest(project, json, done, version),
         :ok <- each(stale(existing, done.written), &rm(project, &1)),
         :ok <- put_marker(project, new_marker(version, sha, done.skipped)) do
      measure(project)
      announce(project, manifest, status(manifest, too_big?, again?))
    end
  end

  # The bodies in the keep set's order, each kept while the folders the kept
  # ones sit in, `.clay` among them, number at most 256.
  defp within_folders(bodies) do
    {kept, _folders, crowded} =
      bodies
      |> Enum.sort_by(fn {rel, _body} -> {rank(rel), rel} end)
      |> Enum.reduce({%{}, MapSet.new([".clay"]), []}, fn {rel, body}, {kept, folders, crowded} ->
        with_rel = Enum.into(folders(rel), folders)

        if MapSet.size(with_rel) <= @max_folders,
          do: {Map.put(kept, rel, body), with_rel, crowded},
          else: {kept, folders, [rel | crowded]}
      end)

    {kept, crowded}
  end

  defp rank(rel), do: rel |> keep() |> elem(1)

  # The manifest sized as if every file its URLs may name, `rest`, were
  # written: the most the write can make it. Past 1 MiB it is skipped, since
  # each open project page holds it decoded. An invalid one is left for the
  # write to skip.
  defp within_manifest_cap(bodies, project, version) do
    with {json, rest} when is_binary(json) <- Map.pop(bodies, @manifest),
         %{} = manifest <- manifest(json, project, MapSet.new(Map.keys(rest)), version) do
      case encoded_size(manifest, []) do
        size when size > @max_manifest -> {rest, [@manifest], nil}
        size -> {bodies, [], size}
      end
    else
      _ -> {bodies, [], nil}
    end
  end

  # A revision's meta.json as the history sheet and the chat's cards read it;
  # any other file passes.
  defp meta?(rel, body) do
    with ".clay/history/" <> _ <- rel,
         "meta.json" <- Path.basename(rel) do
      case Jason.decode(body) do
        {:ok, %{"n" => n, "files" => f, "label" => l, "at" => a, "source" => s}}
        when is_integer(n) and is_list(f) and is_binary(l) and is_binary(a) and is_binary(s) ->
          Enum.all?(f, &is_binary/1)

        _ ->
          false
      end
    else
      _ -> true
    end
  end

  # The rows the pages read, in the shapes they read them: maps, objects
  # with a string id, name and role, anchors as named 4×4 matrices, a
  # bounding box's size as three numbers, warnings as strings and an error
  # as a string or nil. The worker's URLs name its own key; each is rebuilt
  # for this project when it names a mirrored file, or becomes nil.
  defp manifest(json, project, written, version) do
    case Jason.decode(json) do
      {:ok, %{} = manifest} ->
        url = &url(&1, project, written, version)

        for field <- ~w(objects negatives collisions),
            Map.has_key?(manifest, field),
            reduce: manifest do
          manifest -> Map.update!(manifest, field, &rows(field, &1, url))
        end

      _ ->
        :invalid
    end
  end

  defp rows(field, rows, url) when is_list(rows) do
    for %{} = row <- rows,
        field != "objects" or Enum.all?(~w(id name role), &is_binary(row[&1])) do
      row
      |> Map.put("url", url.(row["url"]))
      |> Map.replace_lazy("anchors", &anchors/1)
      |> Map.replace_lazy("bbox", &bbox/1)
      |> Map.replace_lazy("warnings", &warnings/1)
      |> Map.replace_lazy("error", &error/1)
    end
  end

  defp rows(_field, _rows, _url), do: []

  defp anchors(%{} = anchors), do: Map.filter(anchors, fn {_name, m} -> numbers?(m, 16) end)
  defp anchors(_anchors), do: %{}

  defp bbox(%{"size" => size} = bbox), do: if(numbers?(size, 3), do: bbox)
  defp bbox(_bbox), do: nil

  defp warnings(warnings) when is_list(warnings), do: Enum.filter(warnings, &is_binary/1)
  defp warnings(_warnings), do: []

  defp error(error) when is_binary(error), do: error
  defp error(_error), do: nil

  defp numbers?(list, n),
    do: is_list(list) and length(list) == n and Enum.all?(list, &is_number/1)

  defp url(url, project, written, version) when is_binary(url) do
    with %URI{scheme: nil, host: nil, path: "/project-assets/" <> path, query: query} <-
           URI.parse(url),
         [_key | segments] <- String.split(path, "/"),
         rel = segments |> Enum.map(&URI.decode/1) |> Enum.join("/"),
         true <- MapSet.member?(written, rel) do
      v = URI.decode_query(query || "")["v"]
      v = if is_binary(v) and v =~ ~r/\A[A-Za-z0-9]{1,32}\z/, do: v, else: version
      Downloads.fetch_url(project, rel, v)
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp url(_url, _project, _written, _version), do: nil

  # Files in the order given, each written or skipped, until a write a retry
  # can fix.
  defp put_all(project, files, done) do
    Enum.reduce_while(files, {:ok, done}, fn {rel, body}, {:ok, done} ->
      case put(project, rel, body) do
        :ok -> {:cont, {:ok, %{done | written: MapSet.put(done.written, rel)}}}
        {:skip, _reason} -> {:cont, {:ok, %{done | skipped: [rel | done.skipped]}}}
        retry -> {:halt, retry}
      end
    end)
  end

  # After the files its URLs may name.
  defp put_manifest(_project, nil, done, _version), do: {:ok, nil, done}

  defp put_manifest(project, json, done, version) do
    case manifest(json, project, done.written, version) do
      :invalid ->
        {:ok, nil, %{done | skipped: [@manifest | done.skipped]}}

      manifest ->
        with {:ok, done} <-
               put_all(project, [{@manifest, Jason.encode_to_iodata!(manifest)}], done),
             do: {:ok, if(MapSet.member?(done.written, @manifest), do: manifest), done}
    end
  end

  # Every mount reads the marker, and the skipped paths alone could reach the
  # reader's 16 MiB, so it lists the first 100 and counts them all.
  defp new_marker(version, sha, skipped) do
    %{
      "version" => version,
      "sha256" => sha,
      "skipped" => skipped |> Enum.sort() |> Enum.take(@listed),
      "skipped_count" => length(skipped)
    }
  end

  # Without it the next mount runs the version again, so it is never skipped.
  defp put_marker(project, marker) do
    case put(project, @marker, Jason.encode_to_iodata!(marker, pretty: true)) do
      :ok -> :ok
      {_skip_or_retry, reason} -> {:retry, reason}
    end
  end

  # A new regular file beside the target, under a short name of its own,
  # created exclusively, so no link is followed, then renamed over it.
  defp put(project, rel, body) do
    with {:ok, target} <- target(project, rel),
         :ok <- mkdir(project, Path.dirname(rel)),
         tmp = Path.join(Path.dirname(target), @tmp <> "#{System.unique_integer([:positive])}"),
         :ok <- replace(tmp, target, body) do
      :ok
    else
      {:error, reason} -> failure(rel, reason)
    end
  end

  defp target(project, rel) do
    case Projects.safe_path(project, rel) do
      {:ok, target} -> {:ok, target}
      :error -> {:error, :unsafe_path}
    end
  end

  defp replace(tmp, target, body) do
    with :ok <- File.write(tmp, body, [:exclusive]),
         :ok <- File.rename(tmp, target) do
      :ok
    else
      error ->
        File.rm(tmp)
        error
    end
  end

  defp failure(rel, reason) when reason in @transient, do: {:retry, {rel, reason}}
  defp failure(rel, reason), do: {:skip, {rel, reason}}

  # The project's own folder is never created: an erased project's stays gone.
  defp root(project) do
    case File.lstat(project.dir) do
      {:ok, %{type: :directory}} -> :ok
      _ -> {:retry, :no_project_folder}
    end
  end

  defp mkdir(project, rel) do
    rel
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> each(fn dir ->
      case File.mkdir(Path.join(project.dir, dir)) do
        {:error, :eexist} -> :ok
        result -> result
      end
    end)
  end

  # A stale file, then the folders that leaves empty, up to the project's
  # own. One that can't go for a reason of its own stays.
  defp rm(project, rel) do
    case File.rm(Path.join(project.dir, rel)) do
      result when result in [:ok, {:error, :enoent}] -> prune(project, Path.dirname(rel))
      {:error, reason} when reason in @transient -> {:retry, {rel, reason}}
      {:error, _reason} -> :ok
    end
  end

  defp prune(_project, "."), do: :ok

  defp prune(project, rel) do
    case File.rmdir(Path.join(project.dir, rel)) do
      :ok -> prune(project, Path.dirname(rel))
      {:error, _reason} -> :ok
    end
  end

  # Files of the mirrored kinds this version lacks, and temporary files a run
  # that stopped left. `existing` never holds `.clay/media`, control's alone.
  defp stale(existing, written) do
    Enum.filter(existing, fn rel ->
      temp?(rel) or (keep(rel) != false and not MapSet.member?(written, rel))
    end)
  end

  # Stale files to remove before the writes: temporary files, so none is
  # in a new one's way, a file where this version has a folder, and the
  # files in a folder where it has a file.
  defp in_the_way(existing, targets) do
    folders = MapSet.new(for rel <- targets, folder <- folders(rel), do: folder)

    Enum.filter(stale(existing, targets), fn rel ->
      temp?(rel) or MapSet.member?(folders, rel) or
        Enum.any?(folders(rel), &MapSet.member?(targets, &1))
    end)
  end

  # "a/b/c.scad" has the folders "a" and "a/b".
  defp folders(rel), do: rel |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))

  defp temp?(rel) do
    case Path.basename(rel) do
      @tmp <> n -> n =~ ~r/\A\d+\z/
      _name -> false
    end
  end

  defp files(dir, skip, prefix \\ "") do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          rel = prefix <> name
          path = Path.join(dir, name)

          case File.lstat(path) do
            {:ok, %{type: :directory}} ->
              if rel in skip, do: [], else: files(path, skip, rel <> "/")

            {:ok, %{type: :regular}} ->
              [rel]

            _ ->
              []
          end
        end)

      {:error, _} ->
        []
    end
  end

  # A nil manifest (the worker's settle was cut, or the version didn't fit)
  # empties an open viewer, as a reload would show it, and the chat says why,
  # once per version.
  defp status(manifest, _too_big?, again?) when is_map(manifest) or again?, do: nil
  defp status(nil, true, _again?), do: @too_big
  defp status(nil, false, _again?), do: @undrawn

  defp announce(project, manifest, status) do
    key = Project.key(project)

    if status, do: Chat.append(project, :status, text: status, level: "error")

    Projects.refresh_card(project)
    Chat.broadcast(key, {:project, :changed})
    Chat.broadcast(key, {:viewer, :scene, manifest})
    Chat.broadcast(key, {:history, :changed})
    Phoenix.PubSub.broadcast(Clay.PubSub, Thumbnails.topic(project.tenant_id), {:thumb, key})
    :ok
  end

  ## Budget

  # What a mirror's files charge the budget: each its size in 4 KiB blocks
  # and at least 16 KiB, and each folder they sit in 16 KiB. 16 KiB is
  # mkfs.ext4's default bytes per inode, so the budget's share of the volume
  # bounds its inodes as it does its blocks.
  defp charge(sizes) do
    folders = for {rel, _size} <- sizes, folder <- folders(rel), into: MapSet.new(), do: folder

    Enum.sum(for {_rel, size} <- sizes, do: max(blocks(size), @inode)) +
      MapSet.size(folders) * @inode
  end

  defp blocks(size), do: div(size + @block - 1, @block) * @block

  # At most what the write will charge: the manifest as the plan sized it,
  # at most 1 MiB, the marker as if every file were skipped.
  defp reservation(%{bodies: bodies, skipped: skipped, manifest_size: size}, version, sha) do
    sizes = for {rel, body} <- bodies, rel != @manifest, into: %{}, do: {rel, byte_size(body)}
    sizes = if size, do: Map.put(sizes, @manifest, size), else: sizes
    marker = new_marker(version, sha, skipped ++ Map.keys(bodies))
    charge(Map.put(sizes, @marker, encoded_size(marker, pretty: true)))
  end

  defp encoded_size(term, opts), do: term |> Jason.encode_to_iodata!(opts) |> IO.iodata_length()

  # The charge of the mirror's files on disk: the marker, the mirrored kinds
  # and temporary files a stopped run left. Control's own files aren't the
  # mirror's.
  defp on_disk(project) do
    project.dir
    |> files([".clay/media"])
    |> Enum.filter(&(&1 == @marker or temp?(&1) or keep(&1) != false))
    |> Map.new(fn rel ->
      case File.lstat(Path.join(project.dir, rel)) do
        {:ok, %{size: size}} -> {rel, size}
        {:error, _reason} -> {rel, 0}
      end
    end)
    |> charge()
  end

  # What the write left, in place of the reservation.
  defp measure(project) do
    Repo.update_all(from(m in MirrorRecord, where: m.project_id == ^project.id),
      set: [bytes: on_disk(project)]
    )
  end

  # Before a write, the row holds what is on disk now, the old mirror and
  # any files a stopped attempt left, plus the most this write adds. It
  # replaces an earlier attempt's reservation rather than adding to it, and
  # whatever stops this run, the ledger never holds less than the disk.
  # Then other mirrors are evicted until all of them fit the budget.
  defp reserve(project, reservation) do
    now = DateTime.utc_now()
    bytes = on_disk(project) + reservation

    Repo.insert!(%MirrorRecord{project_id: project.id, bytes: bytes, opened_at: now},
      on_conflict: [set: [bytes: bytes, opened_at: now]],
      conflict_target: :project_id
    )

    budget = Application.get_env(:clay, :mirror_budget, @budget)
    total = Repo.one(from m in MirrorRecord, select: type(coalesce(sum(m.bytes), 0), :integer))

    if total > budget,
      do: each(evictable(project.id, reservation, total - budget, budget), &evict/1),
      else: :ok
  end

  # The other mirrors to evict until they free `excess`: first those past
  # their account's share, furthest past first, then the rest, least
  # recently opened first. An account's share is the budget split evenly
  # among the accounts holding a mirror, or its most recently opened mirror
  # when that is bigger, and its most recently opened mirrors fill it
  # first, so its least recently opened is the furthest past: each eviction
  # takes from the account that holds the most, and a tenant that opens its
  # own pages loses its own mirrors before an account holding less loses
  # any. This run's mirror is the newest in its account and counts as its
  # `reservation`, what it holds once the write replaces the old mirror.
  defp evictable(id, reservation, excess, budget) do
    accounts =
      Repo.one(
        from m in MirrorRecord,
          join: p in Record,
          on: p.id == m.project_id,
          select: count(p.tenant_id, :distinct)
      )

    share = div(budget, max(accounts, 1))

    held =
      from m in MirrorRecord,
        join: p in Record,
        on: p.id == m.project_id,
        select: %{
          project_id: m.project_id,
          tenant_id: p.tenant_id,
          bytes: m.bytes,
          opened_at: m.opened_at,
          held:
            fragment("CASE WHEN ? THEN ? ELSE ? END", m.project_id == ^id, ^reservation, m.bytes)
        }

    mirrors =
      from m in subquery(held),
        windows: [
          account: [partition_by: m.tenant_id, order_by: [desc: m.opened_at, desc: m.project_id]]
        ],
        select: %{
          project_id: m.project_id,
          bytes: m.bytes,
          opened_at: m.opened_at,
          past_share:
            fragment(
              "GREATEST(? - GREATEST(?, ?), 0)",
              over(sum(m.held), :account),
              ^share,
              over(first_value(m.held), :account)
            )
        }

    ranked =
      from m in subquery(mirrors),
        where: m.project_id != ^id,
        windows: [order: [order_by: [desc: m.past_share, asc: m.opened_at, asc: m.project_id]]],
        select: %{
          project_id: m.project_id,
          before: type(over(sum(m.bytes), :order) - m.bytes, :integer)
        }

    Repo.all(
      from r in subquery(ranked),
        where: r.before < ^excess,
        order_by: r.before,
        select: r.project_id
    )
  end

  # Under the project's share lock, as a write is. The marker is replaced
  # first, in one step, so a project evicted halfway mirrors again when
  # opened, a refused version stays refused, and the version it held isn't
  # announced again. Then the mirrored kinds go with the folders they leave
  # empty, then the ledger row. Control's own files stay.
  defp evict(id) do
    share_locked(id, fn
      nil ->
        :ok

      record ->
        project = project(record)

        with :ok <- unmirror(project) do
          Repo.delete_all(from m in MirrorRecord, where: m.project_id == ^id)
          Logger.info(%{event: :mirror_evicted, project_id: id})
          :ok
        end
    end)
  end

  # A project folder that's gone holds nothing to remove.
  defp unmirror(project) do
    Clay.History.hold(project, "agent", fn _save ->
      Clay.Scene.hold(project, fn _replace -> remove_inputs(project) end)
    end)
  end

  defp remove_inputs(project) do
    with :ok <- root(project),
         old = marker(project),
         marker = %{"evicted" => old["version"] || old["evicted"], "failed" => old["failed"]},
         :ok <- put_marker(project, Map.reject(marker, &match?({_key, nil}, &1))) do
      each(stale(files(project.dir, [".clay/media"]), MapSet.new()), &rm(project, &1))
    else
      {:retry, :no_project_folder} -> :ok
      retry -> retry
    end
  end

  ## Failures

  defp refuse(project, version, marker, reason) do
    Logger.warning(%{event: :mirror_refused, project_id: project.id, reason: inspect(reason)})
    # Recorded first, so neither a retry nor the next mount posts it again.
    _ = put_marker(project, Map.put(marker, "failed", version))

    Chat.append(project, :status,
      text: "Clay couldn't show the latest version here. It's saved, so ask Clay to keep going.",
      level: "error"
    )

    :ok
  end

  ## Helpers

  defp marker(project) do
    with {:ok, json} <- File.read(Path.join(project.dir, @marker)),
         {:ok, %{} = marker} <- Jason.decode(json) do
      marker
    else
      _ -> %{}
    end
  end

  defp project(record),
    do: %Project{id: record.id, tenant_id: record.tenant_id, slug: record.slug, dir: record.dir}

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
