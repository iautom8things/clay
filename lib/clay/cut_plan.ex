defmodule Clay.CutPlan do
  @moduledoc """
  Local transport for immutable historical cut bundles.

  `lookup/4` and `copy/4` return validated retained bytes and their declarations.
  They establish no freshness, browser ownership, loaded state or acceptance.
  `:timeout` supplies the original deadline; `:cancelled?` permits cooperative refusal.
  A successful copy transfers ownership of its hidden `copy_root` to the caller.
  Normal returns clean temporary metadata. Forcible caller death can leave an
  unreferenced hidden directory under the existing CLI lifetime contract.
  A displaced allocation can also lose its cleanup name. Replacement paths are
  preserved. Retained regular-file I/O still depends on the filesystem returning.
  """

  alias Clay.{Authz, Cli, Hosted, Project, Projects, Repo}
  alias Clay.Projects.Record

  @metadata_limit 16 * 1024 * 1024
  @candidate_key ~r/\A[0-9a-f]{64}\.[0-9a-f]{64}\z/
  @sha ~r/\A[0-9a-f]{64}\z/
  @default_timeout to_timeout(minute: 30)

  def lookup(actor, project, descriptor, opts \\ []),
    do: transport(:lookup, actor, project, descriptor, opts)

  def copy(actor, project, descriptor, opts \\ []),
    do: transport(:copy, actor, project, descriptor, opts)

  @doc "Verified display-only inspection bytes. This grants no trusted candidate state."
  def display(actor, project, descriptor, opts \\ []) do
    with {:ok, bundle} <- lookup(actor, project, descriptor, opts),
         {:ok, assets} <- inspection_assets(bundle) do
      {:ok,
       Map.merge(bundle, %{"inspection_only" => true, "inspection_required_assets" => assets})}
    end
  end

  @doc """
  The exact files a viewer must load to inspect a bundle, as sorted `file`/`sha256` pairs:
  the rendered source, every model piece and connector, the actual caps, each connection's
  removed and added exterior patches (empty ones included) and the preview overlays.
  They come from the producer's record, not from Scene joints. A legacy joint may have
  no patches; any other missing or contradictory reference refuses.
  """
  def inspection_assets(%{"record" => record, "assets" => inventory})
      when is_map(record) and is_list(inventory) do
    source = get_in(record, ["inputs", "object", "sha256"])
    true = is_binary(source)
    source_asset = asset_ref!(inventory, "inputs/source.stl", "rendered-source")
    true = source_asset["sha256"] == source

    outputs =
      for output <- record["outputs"], output["role"] in ~w(model-piece connector) do
        asset = asset_ref!(inventory, "outputs/" <> output["output"]["file"], output["role"])
        true = asset["ref"] == output["ref"] and is_binary(output["ref"])
        asset
      end

    true = Enum.any?(outputs, &(&1["role"] == "model-piece"))

    caps =
      Enum.flat_map(record["geometry"]["caps"], fn cap ->
        [array_ref!(inventory, cap["triangles"], "actual-cap", [3, 3])] ++
          if(cap["paired_triangles"],
            do: [array_ref!(inventory, cap["paired_triangles"], "actual-paired-cap", [3, 3])],
            else: []
          )
      end)

    overlays =
      if is_map(record["overlays"]),
        do:
          Enum.map(
            ~w(piece.bin caps.bin field.bin),
            &asset_ref!(inventory, "preview/" <> &1, "preview")
          ),
        else: []

    required = [source_asset] ++ outputs ++ caps ++ patch_assets(record, inventory) ++ overlays
    {:ok, required |> Enum.map(&Map.take(&1, ~w(file sha256))) |> Enum.uniq() |> Enum.sort()}
  rescue
    _ -> unavailable_assets("missing or contradictory references", "exact producer geometry")
  catch
    :unsupported_assets -> unavailable_assets("unsupported shape", "mode-correct actual patches")
  end

  def inspection_assets(_bundle),
    do: unavailable_assets("missing", "verified producer record and inventory")

  defp patch_assets(record, inventory) do
    joint = get_in(record, ["effective", "params", "joint"])

    case record["geometry"]["exterior_patches"] do
      %{"status" => "captured", "connections" => connections} when is_list(connections) ->
        true = length(connections) == length(record["connections"])

        true =
          Enum.sort(Enum.map(connections, & &1["connection"])) ==
            Enum.to_list(0..(length(connections) - 1)//1)

        Enum.flat_map(connections, fn connection ->
          Enum.flat_map(~w(removed host_added connector_added), fn kind ->
            patch = connection[kind]
            true = is_boolean(patch["empty"])

            [
              array_ref!(inventory, patch["vertices"], "actual-exterior-" <> kind, [3]),
              array_ref!(inventory, patch["faces"], "actual-exterior-" <> kind, [3])
            ]
          end)
        end)

      %{"status" => "unavailable"} when joint in [nil, "legacy", "glue", "none"] ->
        []

      _ ->
        throw(:unsupported_assets)
    end
  end

  defp asset_ref!(inventory, file, role) do
    case Enum.filter(inventory, &(&1["file"] == file)) do
      [%{"role" => ^role, "sha256" => sha} = asset] when is_binary(sha) ->
        true = Regex.match?(@sha, sha)
        asset

      _ ->
        throw(:unsupported_assets)
    end
  end

  # Float64 vertices and Uint64 faces, sized exactly for their declared shape.
  defp array_ref!(
         inventory,
         %{"file" => file, "dtype" => dtype, "shape" => [count | rest]},
         role,
         rest
       )
       when is_integer(count) and count >= 0 and dtype in ["<f8", "<u8"] do
    asset = asset_ref!(inventory, "geometry/" <> file, role)
    true = asset["size"] == count * Enum.product(rest) * 8
    true = String.ends_with?(file, "faces.bin") == (dtype == "<u8")
    asset
  end

  defp array_ref!(_inventory, _ref, _role, _shape), do: throw(:unsupported_assets)

  defp unavailable_assets(value, bound),
    do:
      {:error,
       %{code: "unavailable", stage: "inspection", field: "assets", value: value, bound: bound}}

  defp transport(operation, actor, project, descriptor, opts) do
    started = System.monotonic_time(:millisecond)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    cancelled? = Keyword.get(opts, :cancelled?, fn -> false end)

    with :ok <- Hosted.local_only(),
         true <- is_integer(timeout) and timeout >= 0 and is_function(cancelled?, 0),
         budget = {started + timeout, cancelled?},
         :ok <- budget(budget),
         {:ok, root} <- authorized_root(actor, project),
         {:ok, id, sha} <- original_identity(descriptor),
         :ok <- budget(budget),
         {:ok, base} <- safe(root, ".clay/cut_candidates"),
         :ok <- mkdir_base(base),
         {:ok, stage} <- stage(root, base, ".transport-") do
      try do
        transfer(operation, actor, project, root, base, stage, id, sha, budget)
      after
        cleanup(stage)
      end
    else
      false -> refusal("invalid_record", "timeout and cancellation options are invalid")
      error -> error
    end
  end

  @doc """
  The project's canonical root, when `actor` may read it and its persisted record (same
  id and tenant) still names that directory. It never imports a record.
  """
  def authorized_root(actor, %Project{id: id, tenant_id: tenant, dir: dir} = project) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         {:ok, _} <- Ecto.UUID.cast(tenant),
         :ok <- Authz.authorize(actor, :read, project),
         %Record{dir: stored} <- Repo.get_by(Record, id: id, tenant_id: tenant),
         {:ok, root} <- safe(dir, "."),
         {:ok, ^root} <- safe(stored, ".") do
      {:ok, root}
    else
      _ -> {:error, :forbidden}
    end
  end

  def authorized_root(_actor, _project), do: {:error, :forbidden}

  defp original_identity(%{"id" => id, "manifest_sha256" => sha})
       when is_binary(id) and is_binary(sha) do
    if Regex.match?(@candidate_key, id) and Regex.match?(@sha, sha),
      do: {:ok, id, sha},
      else:
        refusal(
          "invalid_record",
          "original composite candidate key and manifest SHA256 are required"
        )
  end

  defp original_identity(_descriptor),
    do:
      refusal(
        "invalid_record",
        "original composite candidate key and manifest SHA256 are required"
      )

  defp transfer(:lookup, actor, project, root, _base, stage, id, sha, budget),
    do: invoke(:lookup, actor, project, root, stage, nil, id, sha, budget)

  defp transfer(:copy, actor, project, root, base, stage, id, sha, budget) do
    with {:ok, copied} <- stage(root, base, ".copy-") do
      result =
        try do
          invoke(:copy, actor, project, root, stage, copied, id, sha, budget)
        rescue
          error ->
            cleanup(copied)
            reraise error, __STACKTRACE__
        catch
          kind, reason ->
            cleanup(copied)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      case result do
        {:ok, result} ->
          {:ok, Map.put(result, "copy_root", copied.dir)}

        error ->
          cleanup(copied)
          error
      end
    end
  end

  defp invoke(operation, actor, project, root, stage, copied, id, sha, budget) do
    metadata = Path.join(stage.dir, "manifest.json")
    target_root = if copied, do: copied.dir, else: Path.join(root, ".clay/cut_candidates/bundles")
    [content, _] = String.split(id, ".")
    expected_dir = Path.join(target_root, content)

    with :ok <- budget(budget),
         {:ok, store} <- safe(root, ".clay/cut_candidates/bundles"),
         {:ok, ^metadata} <- safe(root, metadata),
         {:ok, ^expected_dir} <- safe(root, expected_dir),
         :ok <- allocation(root, copied) do
      with_metadata(root, stage, metadata, budget, fn metadata ->
        handoff(
          operation,
          actor,
          project,
          root,
          stage,
          metadata,
          copied,
          store,
          expected_dir,
          id,
          sha,
          budget
        )
      end)
    end
  end

  defp handoff(
         operation,
         actor,
         project,
         root,
         stage,
         metadata,
         copied,
         store,
         expected_dir,
         id,
         sha,
         budget
       ) do
    with :ok <- budget(budget),
         :ok <- allocation(root, copied),
         {:ok, done} <- cli(operation, store, metadata, copied, id, sha, remaining(budget)),
         :ok <- budget(budget),
         :ok <- response(done, id, sha, expected_dir),
         {:ok, raw} <- read_manifest(root, stage, metadata, budget),
         :ok <- digest(raw, sha, done),
         {:ok, manifest} <- decode(raw),
         :ok <- semantic_response(manifest, done),
         :ok <- budget(budget),
         {:ok, ^root} <- authorized_root(actor, project),
         :ok <- budget(budget),
         :ok <- copy_destination(root, copied, expected_dir),
         :ok <- unexpired(done),
         :ok <- deadline(budget) do
      {:ok,
       done
       |> Map.take(~w(id dir bundle_valid manifest_sha256 expires_at capture_status reused))
       |> Map.merge(Map.take(manifest, ~w(record capture dependencies assets)))
       |> Map.put("historical", true)}
    else
      {:ok, _changed_root} -> {:error, :forbidden}
      error -> error
    end
  end

  defp cli(operation, store, metadata, copied, id, sha, remaining) do
    args = [
      "cut-candidate",
      Atom.to_string(operation),
      "--root",
      store,
      "--id",
      id,
      "--manifest-sha256",
      sha,
      "--manifest-out",
      metadata.name,
      "--manifest-device",
      Integer.to_string(metadata.identity.major_device),
      "--manifest-inode",
      Integer.to_string(metadata.identity.inode),
      "--manifest-owner",
      Integer.to_string(metadata.identity.uid),
      "--remaining-ms",
      Integer.to_string(max(remaining, 0))
    ]

    args = if copied, do: args ++ ["--destination-root", copied.dir], else: args

    case Cli.py(args, timeout: max(remaining, 1)) do
      {:ok, %{"ok" => false, "code" => code, "reason" => reason}}
      when is_binary(code) and is_binary(reason) ->
        refusal(code, reason)

      {:ok, %{"ok" => true} = done} ->
        {:ok, done}

      {:ok, _} ->
        refusal("response", "candidate command returned an invalid result")

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp response(done, id, sha, dir) do
    case done do
      %{
        "id" => ^id,
        "manifest_sha256" => ^sha,
        "dir" => ^dir,
        "bundle_valid" => true,
        "manifest_bytes" => size
      }
      when is_integer(size) and size > 0 and size <= @metadata_limit ->
        :ok

      _ ->
        refusal("response", "candidate response differs from the original identity or bounds")
    end
  end

  defp with_metadata(root, stage, filename, budget, fun) do
    with :ok <- budget(budget),
         :ok <- allocation(root, stage),
         {:ok, ^filename} <- safe(root, filename),
         {:ok, file} <- File.open(filename, [:read, :write, :binary, :raw, :exclusive]) do
      try do
        with {:ok, identity} <- file_info(file),
             true <-
               regular?(identity, stage.identity.uid) and identity.size == 0 and
                 identity.inode > 0,
             {:ok, named} <- File.lstat(filename, time: :posix),
             true <- stamp(named) == stamp(identity),
             :ok <- allocation(root, stage) do
          fun.(%{name: filename, file: file, identity: identity})
        else
          {:error, %{code: _}} = error -> error
          _ -> refusal("metadata", "cannot allocate an owned empty regular manifest")
        end
      after
        File.close(file)
      end
    else
      {:error, %{code: _}} = error -> error
      _ -> refusal("metadata", "manifest must be a new exclusively created file")
    end
  end

  defp read_manifest(root, stage, metadata, budget) do
    with :ok <- budget(budget),
         {:ok, filename} <- safe(root, metadata.name),
         true <- filename == metadata.name,
         {:ok, before} <- file_info(metadata.file),
         true <- regular?(before, stage.identity.uid) and same_file?(before, metadata.identity),
         {:ok, named} <- File.lstat(filename, time: :posix),
         true <- stamp(named) == stamp(before),
         {:ok, raw} <- :file.pread(metadata.file, 0, @metadata_limit + 1),
         true <- byte_size(raw) <= @metadata_limit,
         {:ok, after_read} <- file_info(metadata.file),
         true <- stamp(after_read) == stamp(before),
         {:ok, current} <- File.lstat(filename, time: :posix),
         true <- stamp(current) == stamp(before),
         :ok <- budget(budget) do
      {:ok, raw}
    else
      {:error, %{code: code}} = error when code in ["deadline", "cancelled"] -> error
      _ -> refusal("metadata", "manifest must be a bounded owned regular file")
    end
  end

  defp file_info(file) do
    with {:ok, record} <- :file.read_file_info(file, time: :posix),
         do: {:ok, File.Stat.from_record(record)}
  end

  defp same_file?(info, original),
    do:
      info.major_device == original.major_device and info.inode == original.inode and
        info.uid == original.uid

  defp allocation(_root, nil), do: :ok

  defp allocation(root, stage) do
    with {:ok, dir} <- safe(root, stage.dir),
         true <- dir == stage.dir,
         {:ok, info} <- File.lstat(dir, time: :posix),
         true <- info.type == :directory and same_file?(info, stage.identity) do
      :ok
    else
      _ -> refusal("unsafe_path", "allocated candidate directory was displaced or replaced")
    end
  end

  defp copy_destination(_root, nil, _expected_dir), do: :ok

  defp copy_destination(root, copied, expected_dir) do
    with :ok <- allocation(root, copied),
         {:ok, dir} <- safe(root, expected_dir),
         true <- dir == expected_dir,
         {:ok, info} <- File.lstat(dir, time: :posix),
         true <- info.type == :directory and info.uid == copied.identity.uid,
         {:ok, manifest} <- safe(root, Path.join(dir, "bundle.json")),
         {:ok, info} <- File.lstat(manifest, time: :posix),
         true <- regular?(info, copied.identity.uid) do
      :ok
    else
      _ -> refusal("unsafe_path", "completed copy path no longer names its owned bundle")
    end
  end

  defp regular?(info, uid),
    do:
      info.type == :regular and info.links == 1 and info.uid == uid and
        info.size <= @metadata_limit

  defp stamp(info), do: Map.drop(Map.from_struct(info), [:atime])

  defp digest(raw, original, done) do
    actual = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)

    if actual == original and actual == done["manifest_sha256"] and
         byte_size(raw) == done["manifest_bytes"],
       do: :ok,
       else:
         refusal("metadata", "manifest differs from the completed and original SHA256 or size")
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, manifest} when is_map(manifest) -> {:ok, manifest}
      _ -> refusal("metadata", "manifest JSON could not be decoded")
    end
  end

  defp semantic_response(manifest, done) do
    if manifest["id"] == done["id"] and manifest["expires_at"] == done["expires_at"] and
         get_in(manifest, ["capture", "status"]) == done["capture_status"],
       do: :ok,
       else: refusal("response", "manifest and completed candidate response differ")
  end

  defp unexpired(%{"expires_at" => expires}) when is_number(expires) do
    if System.system_time(:millisecond) < expires * 1000,
      do: :ok,
      else: refusal("expired", "retained candidate expired during semantic handoff")
  end

  defp unexpired(_), do: refusal("response", "candidate response has no finite expiry")

  defp safe(root, rel) do
    case Projects.safe_path(root, rel) do
      {:ok, path} -> {:ok, path}
      :error -> refusal("unsafe_path", "candidate path must stay inside its authorized project")
    end
  end

  defp mkdir_base(base) do
    case File.mkdir_p(base) do
      :ok -> :ok
      {:error, reason} -> refusal("io_error", "cannot create candidate area: #{inspect(reason)}")
    end
  end

  defp stage(root, base, prefix) do
    name = prefix <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    with {:ok, dir} <- safe(root, Path.join(base, name)),
         :ok <- File.mkdir(dir),
         {:ok, %{type: :directory} = identity} <- File.lstat(dir, time: :posix) do
      stage = %{dir: dir, identity: identity}

      case File.chmod(dir, 0o700) do
        :ok ->
          {:ok, stage}

        {:error, _} ->
          cleanup(stage)
          refusal("unsafe_path", "cannot make a private candidate stage")
      end
    else
      {:error, %{code: _}} = error -> error
      _ -> refusal("unsafe_path", "cannot create an owned candidate stage")
    end
  end

  defp cleanup(stage) do
    case File.lstat(stage.dir, time: :posix) do
      {:ok, info} ->
        if info.type == :directory and same_file?(info, stage.identity), do: File.rm_rf(stage.dir)

      _ ->
        :ok
    end
  end

  defp remaining({deadline, _}), do: deadline - System.monotonic_time(:millisecond)

  defp deadline(budget) do
    if remaining(budget) > 0,
      do: :ok,
      else: refusal("deadline", "candidate operation exhausted its original deadline")
  end

  defp budget({_deadline, cancelled?} = budget) do
    cond do
      cancelled?.() ->
        refusal("cancelled", "candidate operation was cancelled")

      remaining(budget) <= 0 ->
        refusal("deadline", "candidate operation exhausted its original deadline")

      true ->
        :ok
    end
  end

  defp refusal(code, reason), do: {:error, %{code: code, reason: reason}}
end
