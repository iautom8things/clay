defmodule Clay.Studio.ReelRetention do
  @moduledoc """
  Whole-turn Local replay retention. Only exclusively retained inodes cost budget.

  A sweep lists each workspace folder's `.clay` and walks files only where
  replay data lives. It walks a turn's files again only after the turn recorded,
  and reads reports and journals only in folders that hold check sidecars. A
  size bound that never falls below the inode measure answers a sweep under
  budget; one near the budget walks every retained file.

  Cue recording and check admission sweep a workspace at most once per
  `:sweep_every` milliseconds after the last sweep ended, and a slow sweep
  rests `:rest` (nine) times as long as it ran. Between sweeps a new turn only
  makes room under its project's turn limit, and a check sweeps early when its
  bytes would pass the budget the last sweep measured. `:now` replaces the clock.
  """
  alias Clay.{Project, Projects, SafePath}
  require Logger

  @max_bytes 5_000_000_000
  @max_turns 20
  @sweep_every to_timeout(second: 30)
  @rest 9
  @sweeps __MODULE__
  @reports [
    ".clay/out/objects/*.json",
    ".clay/out/adopt/*.json",
    ".clay/out/mechanics/report.json",
    ".clay/out/scene.json"
  ]

  # Readers, publishers and pruning share this lock. File responses also hold
  # open descriptors after unlink; a frame handoff gets a short persisted lease.
  def locked(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  def sweep(opts \\ []), do: locked(fn -> sweep_locked(opts) end)
  def usage, do: locked(fn -> measure(scan(), []) end)

  @doc """
  Creates the table that remembers each workspace's last sweep, the bytes it
  measured and the size of each turn it walked. `Clay.Studio.ReelWriter` owns
  it. Without it, every admission sweeps and every sweep walks every turn.
  """
  def track_sweeps do
    if :ets.whereis(@sweeps) == :undefined,
      do: :ets.new(@sweeps, [:named_table, :public, :set])

    :ok
  end

  def sweep_locked(opts) do
    started = now(opts)

    {micros, {result, scan}} =
      :timer.tc(fn -> prune(scan(), max_turns(opts), max_bytes(opts), opts) end)

    ended = now(opts)

    remember(
      ended,
      ended - started,
      with({:ok, usage} <- result, do: usage.bytes, else: (_ -> nil))
    )

    Logger.info(
      "reel sweep took #{div(micros, 1000)} ms: walked #{scan.walked} turns, " <>
        "read reports in #{scan.read} folders"
    )

    :telemetry.execute(
      [:clay, :studio, :reel_sweep],
      %{duration_us: micros, walked: scan.walked, read: scan.read},
      %{workspace: Projects.workspace()}
    )

    result
  end

  @doc """
  Whether this workspace's last sweep ended `:sweep_every` milliseconds ago, or
  `:rest` times as long as it ran when that is longer.
  """
  def sweep_due?(opts) do
    case last_sweep() do
      {at, took, _bytes} ->
        rest = Keyword.get(opts, :rest, @rest) * took
        now(opts) - at >= max(Keyword.get(opts, :sweep_every, @sweep_every), rest)

      nil ->
        true
    end
  end

  @doc """
  Makes room for a new turn under its project's turn limit without a sweep. It
  deletes the least recently used turns under `root` that nothing protects. The
  next sweep reclaims their check sidecars.
  """
  def make_room_locked(root, opts), do: make_room(entries_at(root), max_turns(opts))

  defp make_room(entries, max_turns) when length(entries) < max_turns, do: :ok

  defp make_room(entries, max_turns) do
    with {:ok, entries} <- evict(entries, fn _ -> true end), do: make_room(entries, max_turns)
  end

  # A check sweeps when one is due, or at once when its bytes would pass the
  # budget the last sweep measured. Its bytes then count against that measure.
  defp admit(growth, opts) do
    swept =
      if sweep_due?(opts) or not fits?(growth, opts), do: sweep_locked(opts), else: {:ok, nil}

    with {:ok, _} <- swept, do: count(growth)
  end

  defp count(growth) do
    with {at, took, bytes} when is_integer(bytes) <- last_sweep(),
         do: remember(at, took, bytes + growth)

    :ok
  end

  defp fits?(growth, opts) do
    case last_sweep() do
      {_at, _took, bytes} when is_integer(bytes) -> bytes + growth <= max_bytes(opts)
      _ -> false
    end
  end

  defp last_sweep do
    case :ets.lookup(@sweeps, Projects.workspace()) do
      [{_workspace, at, took, bytes}] -> {at, took, bytes}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp remember(at, took, bytes) do
    :ets.insert(@sweeps, {Projects.workspace(), at, took, bytes})
  rescue
    ArgumentError -> false
  end

  defp now(opts), do: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end).()
  defp max_turns(opts), do: min(Keyword.get(opts, :max_turns, @max_turns), @max_turns)
  defp max_bytes(opts), do: min(Keyword.get(opts, :max_bytes, @max_bytes), @max_bytes)

  @doc """
  Stage an already-admitted immutable check artifact without taking the
  node-wide retention lock or running a sweep. Used when copying a project into
  a fork or adopting a staged printability mask whose owning report is written
  to disk right after. Hard-links `:source` on the same filesystem when given,
  falling back to an atomic write.
  """
  def stage_check(project, bytes, extension, opts \\ []) do
    h = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    file = Project.path(project, "out/checks/#{h}#{extension}")
    pin = pin_file(file)
    lease = Integer.to_string(System.system_time(:millisecond) + 60_000)

    with {:ok, _safe} <- Projects.safe_path(project, file),
         :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(pin, lease),
         {:ok, growth} <- write_or_link_check(file, bytes, opts[:source]) do
      if growth > 0, do: count(growth)
      {:ok, file, h}
    else
      error ->
        File.rm(pin)
        error
    end
  end

  defp write_or_link_check(file, bytes, source) do
    cond do
      File.regular?(file) ->
        {:ok, 0}

      is_binary(source) and File.ln(source, file) == :ok ->
        {:ok, 0}

      true ->
        case write_check(file, bytes) do
          :ok -> {:ok, IO.iodata_length(bytes)}
          {:error, :eexist} -> {:ok, 0}
          error -> error
        end
    end
  end

  @doc "Admit immutable check bytes before publication under the shared replay budget."
  def store_check(project, bytes, extension, opts \\ []) do
    locked(fn ->
      h = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      file = Project.path(project, "out/checks/#{h}#{extension}")
      pin = pin_file(file)
      lease = Integer.to_string(System.system_time(:millisecond) + 60_000)
      growth = if File.regular?(file), do: 0, else: IO.iodata_length(bytes)

      pin_growth = if File.regular?(pin), do: 0, else: byte_size(lease)

      keep =
        for candidate <- [file, pin],
            {:ok, safe} <- [Projects.safe_path(project, candidate)],
            do: safe

      opts = Keyword.merge(opts, reserve_bytes: growth + pin_growth, keep_files: keep)

      with {:ok, _safe} <- Projects.safe_path(project, file),
           :ok <- admit(growth + pin_growth, opts),
           :ok <- File.mkdir_p(Path.dirname(file)),
           :ok <- File.write(pin, lease),
           :ok <- if(File.regular?(file), do: :ok, else: write_check(file, bytes)) do
        {:ok, file, h}
      else
        error ->
          File.rm(pin)
          error
      end
    end)
  end

  defp write_check(file, bytes) do
    tmp = file <> ".#{System.unique_integer([:positive])}.tmp"

    try do
      with :ok <- File.write(tmp, bytes, [:binary, :exclusive]), do: File.rename(tmp, file)
    after
      File.rm(tmp)
    end
  end

  @doc """
  Release the short publication pin once a cue owns the bytes. A cue owns them
  when the writer has recorded it, so this waits for the writer first. If the
  writer is behind, the pin stays and its lease ends it. A report written to
  disk owns its bytes at once: release its pins with `release_pin/1`.
  """
  def release_check(file) do
    if Process.whereis(Clay.Studio.ReelWriter) == nil or Clay.Studio.ReelWriter.sync() == :ok,
      do: release_pin(file),
      else: :ok
  end

  @doc "Release the short publication pin now, without waiting for the writer."
  def release_pin(file) do
    locked(fn ->
      File.rm(pin_file(file))
      :ok
    end)
  end

  @doc """
  Release a staged check's pin without taking the node-wide lock. Safe only
  after the owning report on disk (such as `out/adopt/*.json` or
  `out/objects/*.json`) has been atomically written, since sweeps check pins
  before reading reports.
  """
  def release_staged_pin(file) do
    File.rm(pin_file(file))
    :ok
  end

  defp pin_file(file), do: file <> ".pin-#{:erlang.phash2(self())}"

  def entries(project) do
    with {:ok, root} <- Projects.safe_path(project, ".clay/reel") do
      entries_at(root)
    else
      _ -> []
    end
  end

  def read_json(file) do
    with {:ok, bytes} <- File.read(file), {:ok, %{} = value} <- Jason.decode(bytes) do
      value
    else
      _ -> nil
    end
  end

  def write_json(file, value) do
    tmp = file <> ".#{System.unique_integer([:positive])}.tmp"

    try do
      with :ok <- File.write(tmp, Jason.encode!(value), [:exclusive]), do: File.rename(tmp, file)
    after
      File.rm(tmp)
    end
  end

  # Lists each workspace folder's `.clay` for turns and check folders. Listing
  # follows links, so a folder is resolved before a sweep counts, reads or
  # deletes anything under it.
  defp scan do
    with {:ok, workspace} <- Projects.safe_path(Projects.workspace(), "."),
         {:ok, names} <- ls(workspace) do
      trees = Enum.map(names, &tree(workspace, &1))
      entries = for tree <- trees, entry <- tree.entries, do: entry
      {entries, walked} = Enum.map_reduce(entries, 0, &bound/2)
      outs = Enum.flat_map(trees, & &1.outs)
      %{workspace: workspace, entries: entries, outs: outs, walked: walked, read: 0}
    else
      _ -> %{workspace: nil, entries: [], outs: [], walked: 0, read: 0}
    end
  end

  defp tree(workspace, name) do
    case ls(Path.join([workspace, name, ".clay"])) do
      {:ok, names} ->
        entries =
          with true <- "reel" in names,
               {:ok, root} <- SafePath.resolve_under(workspace, "#{name}/.clay/reel") do
            for entry <- entries_at(root), do: Map.put(entry, :tree, name)
          else
            _ -> []
          end

        main = if "out" in names, do: out(workspace, name, "#{name}/.clay/out"), else: []
        drafts = if "drafts" in names, do: drafts(workspace, name), else: []
        %{entries: entries, outs: main ++ drafts}

      _ ->
        %{entries: [], outs: []}
    end
  end

  defp drafts(workspace, name) do
    case ls(Path.join([workspace, name, ".clay/drafts"])) do
      {:ok, drafts} ->
        Enum.flat_map(drafts, &out(workspace, name, "#{name}/.clay/drafts/#{&1}/.clay/out"))

      _ ->
        []
    end
  end

  # One `.clay/out` with a checks or printability folder. Its sidecars are
  # everything in `checks` and the legacy facet masks in `printability`.
  defp out(workspace, tree, rel) do
    with {:ok, names} <- ls(Path.join(workspace, rel)),
         true <- "checks" in names or "printability" in names do
      checks = if "checks" in names, do: checks(workspace, rel), else: []
      masks = if "printability" in names, do: masks(workspace, rel), else: []
      [%{tree: tree, rel: rel, files: checks ++ masks}]
    else
      _ -> []
    end
  end

  defp checks(workspace, rel) do
    with {:ok, [_ | _]} <- ls(Path.join([workspace, rel, "checks"])),
         {:ok, root} <- SafePath.resolve_under(workspace, "#{rel}/checks") do
      files(root)
    else
      _ -> []
    end
  end

  defp masks(workspace, rel) do
    printability = Path.join([workspace, rel, "printability"])

    found =
      for {:ok, parts} <- [ls(printability)],
          part <- parts,
          {:ok, names} <- [ls(Path.join(printability, part))],
          name <- names,
          String.starts_with?(name, "mask-") and String.ends_with?(name, ".json"),
          do: Path.join(part, name)

    with [_ | _] <- found,
         {:ok, root} <- SafePath.resolve_under(workspace, "#{rel}/printability") do
      for file <- found,
          {:ok, safe} <- [SafePath.resolve_under(root, file)],
          {:ok, %{type: :regular} = stat} <- [File.lstat(safe, [:raw])],
          do: {safe, stat}
    else
      _ -> []
    end
  end

  defp entries_at(root) do
    with {:ok, dirs} <- ls(root) do
      for dir <- dirs,
          Regex.match?(~r/\A[a-f0-9]{64}\z/, dir),
          path = Path.join(root, dir),
          {:ok, %{type: :directory}} <- [File.lstat(path, [:raw])],
          file = Path.join(path, "meta.json"),
          {:ok, %{type: :regular}} <- [File.lstat(file, [:raw])],
          {:ok, bytes} <- [:file.read_file(file, [:raw])],
          {:ok, %{"turn_id" => turn, "accessed" => accessed} = meta} <- [Jason.decode(bytes)],
          is_binary(turn) and is_integer(accessed),
          do: %{root: root, dir: path, meta: meta, meta_bytes: byte_size(bytes)}
    else
      _ -> []
    end
  end

  # Frames are immutable inodes and a journal grows only when its turn records,
  # so a turn's file sizes change only with its `through_seq`. `:bytes` counts
  # every file in full, which never falls below the inode measure.
  defp bound(entry, walked) do
    key = {:turn, entry.dir}
    version = {entry.meta["started"], entry.meta["through_seq"]}

    {bytes, walked} =
      case lookup(key) do
        [{^key, ^version, bytes}] ->
          {bytes, walked}

        _ ->
          meta = Path.join(entry.dir, "meta.json")

          bytes =
            for {file, stat} <- files(entry.dir), file != meta, reduce: 0 do
              total -> total + stat.size
            end

          insert({key, version, bytes})
          {bytes, walked + 1}
      end

    {Map.put(entry, :bytes, bytes + entry.meta_bytes), walked}
  end

  defp lookup(key) do
    :ets.lookup(@sweeps, key)
  rescue
    ArgumentError -> []
  end

  defp insert(row) do
    :ets.insert(@sweeps, row)
  rescue
    ArgumentError -> false
  end

  defp forget(dir) do
    :ets.delete(@sweeps, {:turn, dir})
    :ets.delete(@sweeps, {:references, dir})
  rescue
    ArgumentError -> false
  end

  defp prune(scan, max_turns, max_bytes, opts) do
    scan = collect_checks(scan, opts)
    counts = Enum.frequencies_by(scan.entries, & &1.root)
    reserve_bytes = Keyword.get(opts, :reserve_bytes, 0)
    usage = measure(scan, opts, max_bytes - reserve_bytes)
    reserve = Keyword.get(opts, :reserve_root)

    crowded = fn root ->
      Map.get(counts, root, 0) > max_turns - if(root == reserve, do: 1, else: 0)
    end

    over_bytes? = usage.bytes + reserve_bytes > max_bytes

    if over_bytes? or Enum.any?(Map.keys(counts), crowded) do
      eligible? =
        &(&1.dir != Keyword.get(opts, :protect_dir) and (over_bytes? or crowded.(&1.root)))

      case evict(scan.entries, eligible?) do
        {:ok, entries} -> prune(%{scan | entries: entries}, max_turns, max_bytes, opts)
        error -> {error, scan}
      end
    else
      {{:ok, usage}, scan}
    end
  end

  # Deletes the least recently used turn that `eligible?` allows and nothing protects.
  defp evict(entries, eligible?) do
    candidate =
      entries
      |> Enum.filter(&(eligible?.(&1) and not protected?(&1.meta)))
      |> Enum.min_by(& &1.meta["accessed"], fn -> nil end)

    case candidate && File.rm_rf(candidate.dir) do
      nil ->
        {:error, :busy}

      {:ok, _} ->
        forget(candidate.dir)
        {:ok, List.delete(entries, candidate)}

      {:error, reason, _} ->
        {:error, reason}
    end
  end

  defp protected?(meta) do
    Map.get(meta, "lease_until", 0) > System.system_time(:millisecond) or
      (meta["closed"] != true and recording?(meta))
  end

  defp recording?(%{"registered" => true} = meta) do
    Enum.any?(Registry.lookup(Clay.AgentRegistry, {:studio_turn, meta["project_id"]}), fn
      {_, turn} -> turn == meta["turn_id"]
    end)
  end

  defp recording?(meta), do: owner_alive?(meta["owner"])

  defp owner_alive?(owner) when is_binary(owner) do
    with {:ok, bytes} <- Base.decode64(owner),
         pid when is_pid(pid) <- :erlang.binary_to_term(bytes, [:safe]),
         do: node(pid) == node() and Process.alive?(pid),
         else: (_ -> false)
  rescue
    _ -> false
  end

  defp owner_alive?(_), do: false

  # Under `limit`, the size bound answers without walking a turn's files.
  # Otherwise every retained file is measured by inode.
  defp measure(scan, opts, limit \\ nil) do
    reserved =
      for file <- Keyword.get(opts, :reserve_files, []),
          {:ok, stat} <- [File.lstat(file, [:raw])],
          do: {file, stat}

    checks = for out <- scan.outs, file <- out.files, do: file
    turns = length(scan.entries)

    bound =
      Enum.sum_by(scan.entries, & &1.bytes) +
        Enum.sum_by(checks ++ reserved, fn {_file, stat} -> stat.size end)

    if is_integer(limit) and bound <= limit do
      %{bytes: bound, turns: turns}
    else
      files =
        (Enum.flat_map(scan.entries, &files(&1.dir)) ++ checks ++ reserved)
        |> Enum.uniq_by(&elem(&1, 0))

      bytes =
        files
        |> Enum.group_by(fn {_file, stat} ->
          {stat.major_device, stat.minor_device, stat.inode}
        end)
        |> Enum.reduce(0, fn {_inode, links}, total ->
          {_, stat} = hd(links)
          # Admission reserves shared meshes too, since publication may remove
          # their last source link before the next cue. Usage charges replay alone.
          if Keyword.get(opts, :reserve_shared, false) or stat.links == length(links),
            do: total + stat.size,
            else: total
        end)

      %{bytes: bytes, turns: turns}
    end
  end

  # Check sidecars and legacy facet masks belong to replay. Working collision
  # files, source meshes, exports, History and connector artifacts never do.
  # A report or journal keeps only sidecars in its own workspace folder, so a
  # sweep reads them only in folders that hold sidecars.
  defp collect_checks(scan, opts) do
    held = for out <- scan.outs, out.files != [], into: MapSet.new(), do: out.tree
    if MapSet.size(held) == 0, do: scan, else: collect_checks(scan, opts, held)
  end

  defp collect_checks(scan, opts, held) do
    now = System.system_time(:millisecond)
    artifacts = for out <- scan.outs, {file, _stat} <- out.files, do: file

    {pins, expired} =
      artifacts
      |> Enum.filter(&String.contains?(&1, ".pin-"))
      |> Enum.split_with(fn file ->
        with {:ok, bytes} <- File.read(file),
             {until, ""} <- Integer.parse(bytes),
             do: until > now,
             else: (_ -> false)
      end)

    Enum.each(expired, &File.rm/1)

    roots =
      for out <- scan.outs,
          out.tree in held,
          {:ok, dir} <- [SafePath.resolve_under(scan.workspace, out.rel)],
          do: dir |> Path.dirname() |> Path.dirname()

    reports =
      for root <- roots,
          pattern <- @reports,
          file <- Path.wildcard(Path.join(root, pattern), match_dot: true),
          do: {root, read_json(file)}

    kept =
      (Keyword.get(opts, :keep_files, []) ++
         pins ++ Enum.map(pins, &(String.split(&1, ".pin-") |> hd())))
      |> Enum.reduce(MapSet.new(), &keep_reference/2)

    kept =
      Enum.reduce(reports, kept, fn {root, value}, acc -> references(root, value, acc) end)

    kept =
      for entry <- scan.entries, entry.tree in held, reduce: kept do
        acc -> MapSet.union(acc, journal_references(entry))
      end

    gone =
      for file <- artifacts,
          not MapSet.member?(kept, file),
          File.rm(file) in [:ok, {:error, :enoent}],
          into: MapSet.new(),
          do: file

    outs =
      Enum.map(scan.outs, fn out ->
        %{out | files: Enum.reject(out.files, &MapSet.member?(gone, elem(&1, 0)))}
      end)

    %{scan | outs: outs, read: scan.read + length(roots)}
  end

  # A journal changes only when its turn records, and the sidecars it names are
  # immutable, so a sweep reads a journal again only after its turn recorded.
  defp journal_references(entry) do
    key = {:references, entry.dir}
    version = {entry.meta["started"], entry.meta["through_seq"]}

    case lookup(key) do
      [{^key, ^version, kept}] ->
        kept

      _ ->
        project_dir = entry.root |> Path.dirname() |> Path.dirname()

        kept =
          for {:ok, bytes} <- [:file.read_file(Path.join(entry.dir, "events.jsonl"), [:raw])],
              line <- String.split(bytes, "\n", trim: true),
              {:ok, row} <- [Jason.decode(line)],
              reduce: MapSet.new() do
            acc -> references(project_dir, row, acc)
          end

        insert({key, version, kept})
        kept
    end
  end

  defp references(root, value, kept) when is_map(value) do
    Enum.reduce(value, kept, fn
      {key, path}, acc when key in ["path", "replay_url", "url"] and is_binary(path) ->
        with true <- may_name_check?(key, path),
             {:ok, file} <- reference_path(root, key, path),
             true <- check_artifact?(file) do
          keep_reference(file, acc)
        else
          _ -> acc
        end

      {_, child}, acc ->
        references(root, child, acc)
    end)
  end

  defp references(root, values, kept) when is_list(values),
    do: Enum.reduce(values, kept, &references(root, &1, &2))

  defp references(_root, _value, kept), do: kept

  # A path resolves under its report's folder, so one that names a sidecar
  # spells out its `checks` folder or its `mask-` file. Others skip resolving.
  defp may_name_check?("path", path), do: String.contains?(path, ["checks", "mask-"])
  defp may_name_check?(_key, _url), do: true

  defp reference_path(root, "path", path), do: Projects.safe_path(root, path)

  defp reference_path(root, _key, url) do
    # Draft URLs are authenticated through Main; relative report paths belong
    # to the draft itself. Both roots must belong to the routed project.
    with %URI{host: nil, scheme: nil, path: path} when is_binary(path) <- URI.parse(url),
         ["", "files", owner, relative] <- String.split(path, "/", parts: 4),
         relative = URI.decode(relative),
         true <- check_artifact?(relative),
         {:ok, project} <- Projects.get(owner),
         {:ok, _} <- Projects.safe_path(project, root) do
      Projects.safe_path(project, relative)
    else
      _ -> :error
    end
  end

  defp check_artifact?(file) do
    String.contains?("/" <> file, "/.clay/out/checks/") or
      (String.contains?("/" <> file, "/.clay/out/printability/") and
         String.starts_with?(Path.basename(file), "mask-"))
  end

  defp keep_reference(file, kept) do
    if MapSet.member?(kept, file) do
      kept
    else
      kept = MapSet.put(kept, file)

      if Path.extname(file) == ".json" and Path.basename(Path.dirname(file)) == "checks" do
        root = file |> Path.dirname() |> Path.dirname() |> Path.dirname() |> Path.dirname()
        references(root, read_json(file), kept)
      else
        kept
      end
    end
  end

  defp files(dir) do
    case ls(dir) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          file = Path.join(dir, name)

          case File.lstat(file, [:raw]) do
            {:ok, %{type: :directory}} -> files(file)
            {:ok, %{type: :regular} = stat} -> [{file, stat}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  # Raw calls keep a sweep out of the one file server process that page loads
  # also wait on.
  defp ls(dir) do
    with {:ok, names} <- :prim_file.list_dir(dir),
         do: {:ok, Enum.map(names, &IO.chardata_to_string/1)}
  end
end
