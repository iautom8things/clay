defmodule Clay.Storage.CheckpointReaderTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  alias Clay.Storage.{Archive, CheckpointReader}

  @moduletag :tmp_dir

  # A ustar header block for a `size`-byte entry.
  defp header(name, size, type \\ ?0) do
    header =
      <<pad(name, 100)::binary, pad("0000644", 8)::binary, pad("0000000", 8)::binary,
        pad("0000000", 8)::binary,
        pad(String.pad_leading(Integer.to_string(size, 8), 11, "0"), 12)::binary,
        pad("00000000000", 12)::binary, "        ", type, pad("", 100)::binary, "ustar\0", "00",
        pad("", 247)::binary>>

    sum = header |> :binary.bin_to_list() |> Enum.sum()
    checksum = pad(String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> "\0 ", 8)
    <<before::binary-size(148), _::binary-size(8), rest::binary>> = header
    [before, checksum, rest]
  end

  # A ustar entry: header block, then the body padded to 512 bytes.
  defp entry(name, body, type \\ ?0) do
    padding = :binary.copy(<<0>>, rem(512 - rem(byte_size(body), 512), 512))
    header(name, byte_size(body), type) ++ [body, padding]
  end

  # A pax extended-header record, whose length counts its own digits.
  defp pax_record(key, value) do
    record = " #{key}=#{value}\n"
    size = byte_size(record)
    length = Enum.find((size + 1)..(size + 10), &(&1 == size + byte_size(Integer.to_string(&1))))
    "#{length}#{record}"
  end

  defp pad(value, size), do: value <> :binary.copy(<<0>>, size - byte_size(value))

  defp archive(entries),
    do: :zstd.compress([entries, :binary.copy(<<0>>, 1024)]) |> IO.iodata_to_binary()

  defp read(entries, keep \\ fn _ -> true end), do: CheckpointReader.read(archive(entries), keep)

  # One empty file per `n` in `range`, named by a pax `path` record, compressed
  # as it is built so the test never holds the expanded archive.
  defp stream_archive(range, path) do
    {:ok, context} = :zstd.context(:compress)

    try do
      body =
        for n <- range do
          pax = entry("PaxHeaders/#{n}", pax_record("path", path.(n)), ?x)
          compress(context, [pax, entry("f", "")])
        end

      {:done, tail} = :zstd.finish(context, :binary.copy(<<0>>, 1024))
      IO.iodata_to_binary([body, tail])
    after
      :zstd.close(context)
    end
  end

  defp compress(context, input) do
    case :zstd.stream(context, input) do
      {:continue, out} -> out
      {:continue, rest, out} -> [out | compress(context, rest)]
    end
  end

  # Reads `archive` in a process of its own and returns the result with what
  # that process holds once it has it: its heap and every binary it references.
  defp held(archive, keep?) do
    test = self()

    pid =
      spawn_link(fn ->
        result = CheckpointReader.read(archive, keep?)
        :erlang.garbage_collect()
        send(test, {:read, self(), result})

        receive do
          :done -> result
        end
      end)

    assert_receive {:read, ^pid, result}, to_timeout(minute: 1)
    [memory: heap, binary: binaries] = Process.info(pid, [:memory, :binary])
    send(pid, :done)

    {result,
     heap + (binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum())}
  end

  test "reads what the packer writes, long paths included", %{tmp_dir: tmp} do
    project = Path.join(tmp, "project")
    deep = Path.join([project, String.duplicate("d", 80), String.duplicate("e", 80)])
    File.mkdir_p!(Path.join(project, ".clay"))
    File.mkdir_p!(deep)
    File.write!(Path.join(project, "lid.scad"), "cube(5);\n")
    File.write!(Path.join(project, ".clay/scene.json"), "{}")
    File.write!(Path.join(deep, "mesh.stl"), :crypto.strong_rand_bytes(200_000))

    {:ok, %{path: path}} = Archive.pack(project, Path.join(tmp, "checkpoint.tar.zst"))
    data = File.read!(path)

    assert {:ok, %{files: files, bodies: bodies}} =
             CheckpointReader.read(data, &String.ends_with?(&1, ".scad"))

    assert files["lid.scad"] == :crypto.hash(:sha256, "cube(5);\n")
    assert files[".clay/scene.json"] == :crypto.hash(:sha256, "{}")
    mesh = Path.relative_to(Path.join(deep, "mesh.stl"), project)
    assert files[mesh] == :crypto.hash(:sha256, File.read!(Path.join(deep, "mesh.stl")))
    assert bodies == %{"lid.scad" => "cube(5);\n"}
  end

  test "links, escaping paths, duplicates, corrupt headers and trailing data fail the read" do
    assert {:ok, %{files: %{"a.scad" => _}}} = read([entry("a.scad", "x")])
    assert {:error, :invalid_checkpoint} = read([entry("link.scad", "", ?2)])
    assert {:error, :invalid_checkpoint} = read([entry("../evil.scad", "x")])
    assert {:error, :invalid_checkpoint} = read([entry("/etc/passwd", "x")])
    assert {:error, :invalid_checkpoint} = read([entry("a.scad", "x"), entry("a.scad", "y")])

    [before, _checksum | rest] = entry("a.scad", "x")
    assert {:error, :invalid_checkpoint} = read([before, "0000000\0" | rest])

    junk = IO.iodata_to_binary(:zstd.compress("junk"))
    trailing = archive([entry("a.scad", "x")]) <> junk
    assert {:error, :invalid_checkpoint} = CheckpointReader.read(trailing, fn _ -> false end)

    data = archive([entry("a.scad", String.duplicate("x", 5000))])

    assert {:error, :truncated_checkpoint} =
             CheckpointReader.read(binary_part(data, 0, 20), fn _ -> false end)

    assert {:error, :invalid_checkpoint} = CheckpointReader.read("not zstd", fn _ -> false end)
  end

  test "paths and kept bodies don't hold on to the decompressed archive" do
    # Each entry's path and body would otherwise keep a whole decompressed
    # chunk alive: 9,000 such entries held over 1 GB.
    zeros = :binary.copy(<<0>>, 130_000)
    long = String.duplicate("n", 85)
    pax = String.duplicate("p", 120) <> "/lid.scad"

    entries = [
      entry("PaxHeaders/lid", pax_record("path", pax), ?x),
      entry("ignored", "cube(5);\n"),
      for(n <- 1..20, do: [entry("#{long}#{n}.stl", zeros), entry("#{long}#{n}.scad", "x")])
    ]

    assert {:ok, %{files: files, bodies: bodies}} = read(entries, &String.ends_with?(&1, ".scad"))
    assert map_size(files) == 41
    assert bodies[pax] == "cube(5);\n"

    for binary <- Map.keys(files) ++ Map.keys(bodies) ++ Map.values(bodies),
        do: assert(:binary.referenced_byte_size(binary) == byte_size(binary))
  end

  test "a path over 4096 bytes fails the read, however small the archive" do
    # One file, so only the per-path cap can refuse it.
    one =
      &[entry("PaxHeaders/f", pax_record("path", String.duplicate("d", &1)), ?x), entry("f", "")]

    assert {:ok, %{files: files}} = read(one.(4096), fn _ -> false end)
    assert Map.keys(files) == [String.duplicate("d", 4096)]
    assert {:error, :checkpoint_too_large} = read(one.(4097), fn _ -> false end)

    # 18,000 empty files with 64,000-byte pax paths: 1.1 GB of paths held
    # after a read that passed.
    long = String.duplicate("d", 64_000)
    archive = stream_archive(1..18_000, &"#{long}/#{&1}")
    assert byte_size(archive) < 300 * 1024

    assert {{:error, :checkpoint_too_large}, held} = held(archive, fn _ -> false end)
    assert held < 2 * 1024 * 1024
  end

  test "paths count against a 16 MiB budget" do
    long = String.duplicate("d", 4096 - 6)
    path = &"#{long}/#{String.pad_leading("#{&1}", 5, "0")}"
    assert byte_size(path.(1)) == 4096

    # 4,096 such paths are 16 MiB, and the result holds about that much.
    assert {{:ok, %{files: files}}, held} = held(stream_archive(1..4096, path), fn _ -> false end)
    assert map_size(files) == 4096
    assert held < 20 * 1024 * 1024

    assert {{:error, :checkpoint_too_large}, held} =
             held(stream_archive(1..4097, path), fn _ -> false end)

    assert held < 20 * 1024 * 1024
  end

  test "kept bodies are bounded; other files are only hashed" do
    big = :binary.copy("x", 4 * 1024 * 1024 + 1)
    assert {:error, :body_too_large} = read([entry("big.scad", big)])
    assert {:ok, %{bodies: bodies}} = read([entry("big.stl", big)], &(&1 =~ ".scad"))
    assert bodies == %{}
  end

  test "with oversize: :skip, a file over its cap or past the total is skipped and listed" do
    keep = fn path ->
      cond do
        String.ends_with?(path, ".scad") -> {1000, 0}
        String.ends_with?(path, ".stl") -> {1000, 1}
        true -> false
      end
    end

    read = &CheckpointReader.read(archive(&1), keep, max_kept: &2, oversize: :skip)
    mesh = &:binary.copy(<<&1>>, 600)

    # Over its own cap, and past the total once the rest is kept.
    assert {:ok, %{bodies: bodies, skipped: skipped, files: files}} =
             read.(
               [
                 entry("a.scad", "x"),
                 entry("big.scad", String.duplicate("y", 1001)),
                 entry("one.stl", mesh.(1)),
                 entry("two.stl", mesh.(2)),
                 entry("notes.txt", "z")
               ],
               1000
             )

    assert bodies == %{"a.scad" => "x", "one.stl" => mesh.(1)}
    assert skipped == ["big.scad", "two.stl"]
    assert map_size(files) == 5

    # A later source takes a mesh's place; a source never takes another source's.
    assert {:ok, %{bodies: bodies, skipped: skipped}} =
             read.(
               [
                 entry("one.stl", mesh.(1)),
                 entry("two.stl", mesh.(2)),
                 entry("b.scad", String.duplicate("b", 800)),
                 entry("c.scad", String.duplicate("c", 800))
               ],
               1500
             )

    assert Map.keys(bodies) |> Enum.sort() == ["b.scad", "one.stl"]
    assert skipped == ["c.scad", "two.stl"]
    assert bodies |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum() <= 1500

    # read/2 still fails the whole read.
    assert {:error, :body_too_large} =
             CheckpointReader.read(archive([entry("big.scad", :binary.copy("x", 4_194_305))]), fn
               _ -> true
             end)
  end

  test "max_files bounds the kept bodies, empty ones too, and a lower rank takes a higher's place" do
    keep = fn path ->
      cond do
        String.ends_with?(path, ".scad") -> {1000, 0}
        String.ends_with?(path, ".stl") -> {1000, 1}
        true -> false
      end
    end

    entries =
      [entry("a.stl", "aa"), entry("b.stl", "b"), entry("c.stl", "")] ++
        for(n <- 1..4, do: entry("#{n}.scad", ""))

    assert {:ok, %{bodies: bodies, skipped: skipped}} =
             CheckpointReader.read(archive(entries), keep, max_files: 3, oversize: :skip)

    # The sources push out the meshes, the largest first; the fourth finds no mesh left.
    assert Map.keys(bodies) |> Enum.sort() == ["1.scad", "2.scad", "3.scad"]
    assert skipped == ["4.scad", "a.stl", "b.stl", "c.stl"]
  end

  # Each source past the total pushes out one history file: a sort of every
  # kept body per eviction made this take minutes.
  test "evicting stays cheap when every kept file pushes out another" do
    keep = fn path -> if String.ends_with?(path, ".scad"), do: {100, 0}, else: {100, 1} end
    body = :binary.copy("h", 100)
    history = for n <- 1..20_000, do: entry("h/#{n}", body)
    sources = for n <- 1..20_000, do: entry("#{n}.scad", body)
    archive = archive([history, sources])

    {micros, {:ok, %{bodies: bodies, skipped: skipped}}} =
      :timer.tc(fn ->
        CheckpointReader.read(archive, keep, max_kept: 20_000 * 100, oversize: :skip)
      end)

    assert map_size(bodies) == 20_000
    assert Enum.all?(Map.keys(bodies), &String.ends_with?(&1, ".scad"))
    assert length(skipped) == 20_000
    assert micros < 15_000_000
  end

  @tag spec: "clay.checkpoint_reader.entry_cap"
  test "more entries than the packer writes fail the read" do
    assert CheckpointReader.max_entries() == 100_000
    assert File.read!("priv/storage/archive.py") =~ "MAX_ENTRIES = 100_000"
    entries = for i <- 1..4, do: entry("f#{i}", "")

    assert {:error, :checkpoint_too_large} =
             CheckpointReader.read(archive(entries), fn _ -> false end, max_entries: 3)

    assert {:ok, %{files: files}} =
             CheckpointReader.read(archive(Enum.take(entries, 3)), fn _ -> false end,
               max_entries: 3
             )

    assert map_size(files) == 3
  end

  test "an archive that expands past the packer's 1 GB fails the read" do
    {:ok, context} = :zstd.context(:compress)
    zeros = :binary.copy(<<0>>, 16 * 1024 * 1024)
    {:continue, head} = :zstd.stream(context, header("big.stl", 2_000_000_000))

    body =
      for _ <- 1..80 do
        {:continue, out} = :zstd.stream(context, zeros)
        out
      end

    {:done, tail} = :zstd.finish(context, <<>>)
    :zstd.close(context)
    bomb = IO.iodata_to_binary([head, body, tail])

    assert byte_size(bomb) < 100_000
    assert {:error, :checkpoint_too_large} = CheckpointReader.read(bomb, fn _ -> false end)
  end
end
