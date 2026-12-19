defmodule Clay.Storage.CheckpointReader do
  @moduledoc """
  Reads a checkpoint `tar.zst` in memory on the control plane, without writing
  a file or starting a process: the SHA-256 of every regular file, and the
  bodies of the files asked for. `Clay.FitClaims.Hosted` fingerprints scene
  objects from it, and `Clay.Storage.Mirror` copies an allowlist of files out of it into a hosted
  project's directory. Unpacking for real stays on workers
  (`Clay.Storage.Archive`).

  The archive is untrusted. Decompression streams in bounded steps with a
  16 MiB window, and the limits match the packer's: 1 GB expanded and 100,000
  entries. A path is at most 4096 bytes (Linux's `PATH_MAX`) and all of them
  16 MiB, so a small archive of long names can't hold a gigabyte of paths.
  Kept bodies are capped, 4 MiB each and 32 MiB in all unless the caller says
  otherwise, and what the result holds is its own copy, never a slice of a
  decompressed chunk. Links, devices, absolute or `..` paths and duplicates
  fail the whole read.
  """

  @max_expanded 1_000_000_000
  @max_entries 100_000
  @max_path 4096
  @max_paths 16 * 1024 * 1024
  @max_body 4 * 1024 * 1024
  @max_kept 32 * 1024 * 1024
  @step 128 * 1024

  @doc "The entry limit shared with the checkpoint packer."
  def max_entries, do: @max_entries

  @type result :: %{
          files: %{String.t() => binary()},
          bodies: %{String.t() => binary()},
          skipped: [String.t()]
        }

  @typedoc """
  What `keep?` says of a file: `false` or `nil` to only hash it, `true` to
  keep its body under the default cap, a byte cap, or `{cap, rank}`, where a
  lower rank is kept first when bodies run past `max_kept`.
  """
  @type keep :: boolean() | nil | non_neg_integer() | {non_neg_integer(), non_neg_integer()}

  @doc """
  Reads `archive`. `keep?` gets each regular file's path and says whether to
  keep its body. Hashes are raw 32-byte SHA-256 digests.

  Options:

    * `:max_entries` - a lower archive entry cap (100,000 by default)
    * `:max_kept` - the bytes of kept bodies in all (32 MiB)
    * `:max_files` - how many bodies are kept (no limit but the 100,000
      entries)
    * `:oversize` - `:fail` (the default) fails the read on a kept file over
      its cap or past `max_kept`; `:skip` keeps going and lists it in
      `skipped`. A file past `max_kept` or `max_files` first takes the place
      of kept bodies of a higher rank, the highest and then the largest
      first, when that makes room for it.
  """
  @spec read(binary(), (String.t() -> keep()), keyword()) ::
          {:ok, result()} | {:error, atom()}
  def read(archive, keep?, opts \\ []) when is_binary(archive) and is_function(keep?, 1) do
    {:ok, context} = :zstd.context(:decompress, %{windowLogMax: 24})

    state = %{
      buffer: <<>>,
      mode: :header,
      pax: %{},
      files: %{},
      bodies: %{},
      # Kept bodies as {rank, size, path}: the largest gives way first.
      # `ranks` holds each rank's {count, bytes}.
      queue: :gb_sets.empty(),
      ranks: %{},
      skipped: [],
      seen: MapSet.new(),
      entries: 0,
      paths: 0,
      expanded: 0,
      kept: 0,
      count: 0,
      max_entries: min(Keyword.get(opts, :max_entries, max_entries()), @max_entries),
      max_kept: Keyword.get(opts, :max_kept, @max_kept),
      max_files: Keyword.get(opts, :max_files, @max_entries),
      skip?: Keyword.get(opts, :oversize, :fail) == :skip,
      keep?: keep?,
      done: false
    }

    try do
      state = inflate(context, archive, state)
      {:done, tail} = :zstd.finish(context, <<>>)
      state = feed(state, IO.iodata_to_binary(tail))

      if state.done,
        do: {:ok, %{files: state.files, bodies: state.bodies, skipped: Enum.sort(state.skipped)}},
        else: {:error, :truncated_checkpoint}
    catch
      {:checkpoint, reason} -> {:error, reason}
      :error, _ -> {:error, :invalid_checkpoint}
    after
      :zstd.close(context)
    end
  end

  defp inflate(_context, <<>>, state), do: state

  defp inflate(context, input, state) do
    {slice, rest} =
      if byte_size(input) > @step,
        do: {binary_part(input, 0, @step), binary_part(input, @step, byte_size(input) - @step)},
        else: {input, <<>>}

    inflate(context, rest, drain(context, slice, state))
  end

  defp drain(context, input, state) do
    case :zstd.stream(context, input) do
      {:continue, remainder, output} ->
        drain(context, remainder, feed(state, IO.iodata_to_binary(output)))

      {:continue, output} ->
        feed(state, IO.iodata_to_binary(output))
    end
  end

  defp feed(state, <<>>), do: state

  defp feed(state, chunk) do
    expanded = state.expanded + byte_size(chunk)
    if expanded > @max_expanded + @max_entries * 2048, do: fail(:checkpoint_too_large)
    if state.done, do: trailing(chunk)
    parse(%{state | buffer: state.buffer <> chunk, expanded: expanded})
  end

  # After the end-of-archive blocks only zero padding may follow.
  defp trailing(chunk) do
    if chunk != :binary.copy(<<0>>, byte_size(chunk)), do: fail(:invalid_checkpoint)
  end

  defp parse(%{done: true, buffer: buffer} = state) do
    trailing(buffer)
    %{state | buffer: <<>>}
  end

  defp parse(%{mode: :header, buffer: <<block::binary-size(512), rest::binary>>} = state) do
    if block == :binary.copy(<<0>>, 512),
      do: parse(%{state | buffer: rest, done: true}),
      else: parse(header(block, %{state | buffer: rest}))
  end

  defp parse(%{mode: {:skip, n}, buffer: buffer} = state) do
    take = min(n, byte_size(buffer))
    rest = binary_part(buffer, take, byte_size(buffer) - take)
    state = %{state | buffer: rest}
    if take == n, do: parse(%{state | mode: :header}), else: %{state | mode: {:skip, n - take}}
  end

  defp parse(%{mode: {:pax, size, padding}, buffer: buffer} = state)
       when byte_size(buffer) >= size + padding do
    <<records::binary-size(size), _::binary-size(padding), rest::binary>> = buffer
    parse(%{state | mode: :header, buffer: rest, pax: pax(records)})
  end

  defp parse(%{mode: {:file, file}, buffer: buffer} = state) do
    take = min(file.left, byte_size(buffer))
    data = binary_part(buffer, 0, take)
    rest = binary_part(buffer, take, byte_size(buffer) - take)
    hash = :crypto.hash_update(file.hash, data)
    body = if file.body, do: [file.body | data]
    file = %{file | hash: hash, body: body, left: file.left - take}

    if file.left == 0 do
      state = %{
        state
        | buffer: rest,
          mode: {:skip, padding(file.size)},
          files: Map.put(state.files, file.path, :crypto.hash_final(hash))
      }

      parse(
        if body,
          do: %{state | bodies: Map.put(state.bodies, file.path, IO.iodata_to_binary(body))},
          else: state
      )
    else
      %{state | buffer: rest, mode: {:file, file}}
    end
  end

  defp parse(state), do: state

  defp header(block, state) do
    <<name::binary-size(100), _mode::binary-size(24), size::binary-size(12),
      _mtime::binary-size(12), checksum::binary-size(8), type, _link::binary-size(100),
      magic::binary-size(6), _::binary-size(82), prefix::binary-size(155), _::binary>> = block

    checksum!(block, checksum)
    size = octal(size)

    case type do
      ?x ->
        if size > 64 * 1024, do: fail(:invalid_checkpoint)
        %{state | mode: {:pax, size, padding(size)}}

      ?g ->
        %{state | mode: {:skip, size + padding(size)}}

      type when type in [?0, 0, ?5] ->
        path = path(state.pax["path"] || ustar_name(name, prefix, magic))
        entries = state.entries + 1
        paths = state.paths + byte_size(path)
        if entries > state.max_entries or paths > @max_paths, do: fail(:checkpoint_too_large)
        if MapSet.member?(state.seen, path), do: fail(:invalid_checkpoint)

        state = %{
          state
          | pax: %{},
            entries: entries,
            paths: paths,
            seen: MapSet.put(state.seen, path)
        }

        cond do
          type == ?5 -> %{state | mode: {:skip, size + padding(size)}}
          size == 0 -> empty_file(state, path)
          true -> file(state, path, size)
        end

      _ ->
        fail(:invalid_checkpoint)
    end
  end

  defp empty_file(state, path) do
    state = %{state | mode: :header, files: Map.put(state.files, path, :crypto.hash(:sha256, ""))}

    case admit(state, path, 0, cap(state.keep?.(path))) do
      {true, state} -> %{state | bodies: Map.put(state.bodies, path, "")}
      {false, state} -> state
    end
  end

  defp file(state, path, size) do
    {keep?, state} = admit(state, path, size, cap(state.keep?.(path)))

    file = %{
      path: path,
      size: size,
      left: size,
      hash: :crypto.hash_init(:sha256),
      body: keep? && []
    }

    %{state | mode: {:file, file}}
  end

  defp cap(keep) when keep in [nil, false], do: nil
  defp cap(true), do: {@max_body, 0}
  defp cap(cap) when is_integer(cap) and cap >= 0, do: {cap, 0}

  defp cap({cap, rank}) when is_integer(cap) and cap >= 0 and is_integer(rank),
    do: {cap, rank}

  # Whether a kept file's body fits: under its cap, and under max_kept and
  # max_files once bodies of a higher rank have made room for it.
  defp admit(state, _path, _size, nil), do: {false, state}

  defp admit(state, path, size, {cap, _rank}) when size > cap, do: oversize(state, path)

  defp admit(state, path, size, {_cap, rank}) do
    bytes = state.kept + size - state.max_kept
    files = state.count + 1 - state.max_files

    cond do
      bytes <= 0 and files <= 0 ->
        {true, keep(state, path, size, rank)}

      state.skip? and room?(state, rank, bytes, files) ->
        {true, state |> evict(bytes, files) |> keep(path, size, rank)}

      true ->
        oversize(state, path)
    end
  end

  defp room?(state, rank, bytes, files) do
    {count, kept} =
      for {r, {count, kept}} <- state.ranks, r > rank, reduce: {0, 0} do
        {n, b} -> {n + count, b + kept}
      end

    count >= files and kept >= bytes
  end

  defp oversize(%{skip?: true} = state, path),
    do: {false, %{state | skipped: [path | state.skipped]}}

  defp oversize(_state, _path), do: fail(:body_too_large)

  defp keep(state, path, size, rank) do
    %{
      state
      | kept: state.kept + size,
        count: state.count + 1,
        queue: :gb_sets.add({rank, size, path}, state.queue),
        ranks: Map.update(state.ranks, rank, {1, size}, fn {n, b} -> {n + 1, b + size} end)
    }
  end

  # Gives up the largest kept bodies of the highest rank until `bytes` and
  # `files` are freed; room?/4 has checked those ranks hold enough.
  defp evict(state, bytes, files) when bytes <= 0 and files <= 0, do: state

  defp evict(state, bytes, files) do
    {{rank, size, path}, queue} = :gb_sets.take_largest(state.queue)

    state = %{
      state
      | queue: queue,
        ranks: Map.update!(state.ranks, rank, fn {n, b} -> {n - 1, b - size} end),
        bodies: Map.delete(state.bodies, path),
        kept: state.kept - size,
        count: state.count - 1,
        skipped: [path | state.skipped]
    }

    evict(state, bytes - size, files - 1)
  end

  defp ustar_name(name, prefix, "ustar" <> _) do
    case cstring(prefix) do
      "" -> cstring(name)
      prefix -> prefix <> "/" <> cstring(name)
    end
  end

  defp ustar_name(name, _prefix, _magic), do: cstring(name)

  # A relative path inside the project, without `.`, `..` or empty segments.
  # Copied, since it points into a decompressed chunk it would keep alive.
  defp path(path) do
    path = String.trim_trailing(path, "/")
    if byte_size(path) > @max_path, do: fail(:checkpoint_too_large)
    segments = String.split(path, "/")

    if path == "" or not String.valid?(path) or String.starts_with?(path, "/") or
         Enum.any?(segments, &(&1 in ["", ".", ".."])) or String.contains?(path, <<0>>),
       do: fail(:invalid_checkpoint),
       else: :binary.copy(path)
  end

  defp pax(records, acc \\ %{})
  defp pax(<<>>, acc), do: acc

  defp pax(records, acc) do
    with [length, _] <- :binary.split(records, " "),
         {length, ""} <- Integer.parse(length),
         true <- length > 0 and length <= byte_size(records),
         <<record::binary-size(length), rest::binary>> <- records,
         [_, field] <- :binary.split(record, " "),
         [key, value] <- :binary.split(binary_part(field, 0, byte_size(field) - 1), "=") do
      pax(rest, Map.put(acc, key, value))
    else
      _ -> fail(:invalid_checkpoint)
    end
  end

  defp checksum!(block, stored) do
    <<before::binary-size(148), _::binary-size(8), rest::binary>> = block
    sum = Enum.sum(:binary.bin_to_list(before <> "        " <> rest))
    if octal(stored) != sum, do: fail(:invalid_checkpoint)
  end

  defp octal(field) do
    case field |> cstring() |> String.trim() |> Integer.parse(8) do
      {value, ""} when value >= 0 -> value
      _ -> fail(:invalid_checkpoint)
    end
  end

  defp cstring(field), do: field |> :binary.split(<<0>>) |> hd()
  defp padding(size), do: rem(512 - rem(size, 512), 512)
  defp fail(reason), do: throw({:checkpoint, reason})
end
