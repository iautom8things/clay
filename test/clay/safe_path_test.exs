defmodule Clay.SafePathTest do
  use Clay.TestCase, async: true
  @moduletag area: :storage

  alias Clay.{Project, Projects}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "project")
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(Path.join(dir, "nested"))
    File.mkdir_p!(outside)
    File.write!(Path.join(dir, "nested/file.txt"), "inside")
    File.write!(Path.join(outside, "secret.txt"), "outside")
    %{project: %Project{slug: "paths", dir: dir}, outside: outside}
  end

  test "returns real paths through a trusted ancestor alias", %{project: p, tmp_dir: tmp} do
    alias_dir = Path.join(tmp, "alias")
    File.ln_s!(tmp, alias_dir)
    aliased = %{p | dir: Path.join(alias_dir, "project")}

    assert {:ok, path} = Projects.safe_path(aliased, "nested/file.txt")
    assert path == Path.join(p.dir, "nested/file.txt")
    assert {:ok, ^path} = Projects.safe_path(aliased, path)
    assert {:ok, ^path} = Projects.safe_path(aliased, Path.join(aliased.dir, "nested/file.txt"))
    assert {:ok, "nested/file.txt"} = Projects.relative_path(aliased, path)

    assert {:ok, "nested/file.txt"} =
             Projects.relative_path(aliased, Path.join(aliased.dir, "nested/file.txt"))
  end

  test "allows contained normalization and missing destinations", %{project: p} do
    assert {:ok, path} = Projects.safe_path(p, "nested/../new/child.txt")
    assert path == Path.join(p.dir, "new/child.txt")
    assert {:ok, root} = Projects.safe_path(p, ".")
    assert root == p.dir
  end

  test "rejects traversal, absolute outsiders and sibling prefix matches", %{project: p} do
    for path <- [
          "../outside/secret.txt",
          "/etc/passwd",
          p.dir <> "_other/file",
          "../project/nested/file.txt"
        ] do
      assert :error = Projects.safe_path(p, path)
    end
  end

  test "rejects file and directory links, even when their targets stay inside", %{
    project: p,
    outside: outside
  } do
    for {target, name} <- [
          {Path.join(outside, "secret.txt"), "file-link"},
          {outside, "dir-link"},
          {Path.join(p.dir, "nested/file.txt"), "internal-link"},
          {Path.join(p.dir, "nested"), "internal-dir"},
          {Path.join(outside, "missing"), "dangling"},
          {"loop", "loop"}
        ] do
      File.ln_s!(target, Path.join(p.dir, name))
      assert :error = Projects.safe_path(p, name)
      assert :error = Projects.safe_path(p, name <> "/new.txt")
      assert :error = Projects.safe_path(p, name <> "/../nested/file.txt")
    end
  end

  test "rejects a linked project root", %{project: p, outside: outside, tmp_dir: tmp} do
    linked = Path.join(tmp, "linked-project")
    File.ln_s!(outside, linked)
    assert :error = Projects.safe_path(%{p | dir: linked}, "secret.txt")
  end

  # rm_rf runs Python's shutil.rmtree.
  @tag :integration
  @tag spec: "clay.drafting_areas.no_symlinks"
  test "rm_rf deletes links it finds, never what they point to", %{project: p, outside: outside} do
    File.ln_s!(outside, Path.join(p.dir, "nested/dir-link"))
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(p.dir, "file-link"))
    link = Path.join(Path.dirname(p.dir), "project-link")
    File.ln_s!(outside, link)

    assert Clay.SafePath.rm_rf(link) == :ok
    assert Clay.SafePath.rm_rf(p.dir) == :ok
    refute File.exists?(link)
    refute File.exists?(p.dir)
    assert File.ls!(outside) == ["secret.txt"]
    assert File.read!(Path.join(outside, "secret.txt")) == "outside"
    assert Clay.SafePath.rm_rf(p.dir) == :ok
  end

  # Once the delete has started, every subfolder it hasn't reached is swapped for a link to
  # a folder outside. macOS find -delete followed those links in every run of this shape.
  @tag :integration
  @tag spec: "clay.drafting_areas.no_symlinks"
  test "rm_rf never follows a subfolder swapped for a link while it deletes", %{tmp_dir: tmp} do
    names = for i <- 1..100, do: "s#{i}"

    swapped =
      for run <- 1..3 do
        base = Path.join(tmp, "swap-#{run}")
        draft = Path.join(base, "draft")

        for name <- names do
          File.mkdir_p!(Path.join([base, "outside", name]))
          File.write!(Path.join([base, "outside", name, "keep"]), "outside", [:raw])
          File.mkdir_p!(Path.join(draft, name))
          for i <- 1..10, do: File.write!(Path.join([draft, name, "f#{i}"]), "draft", [:raw])
        end

        swapper =
          Task.async(fn ->
            swap_once_started(base, names, System.monotonic_time(:millisecond) + 5_000)
          end)

        Clay.SafePath.rm_rf(draft)
        swapped = Task.await(swapper, 10_000)

        lost = Enum.reject(names, &File.exists?(Path.join([base, "outside", &1, "keep"])))
        assert lost == [], "the delete followed #{length(lost)} links to folders outside"
        swapped
      end

    assert Enum.sum(swapped) > 0, "the delete finished before any swap"
  end

  # BSD find exits 0 when it can't delete a file.
  @tag :integration
  test "rm_rf fails when it leaves anything", %{project: p} do
    locked = Path.join(p.dir, "nested")
    File.chmod!(locked, 0o500)
    on_exit(fn -> File.chmod(locked, 0o700) end)

    # Root ignores the mode bits.
    if File.write(Path.join(locked, "probe"), "") == {:error, :eacces} do
      assert {:error, "Permission denied"} = Clay.SafePath.rm_rf(p.dir)
      assert File.read!(Path.join(locked, "file.txt")) == "inside"
    end
  end

  # Four loops link the path as soon as the folder is gone, as an agent's would. The check
  # after Python exited read their link as a folder the delete couldn't empty.
  @tag :integration
  @tag spec: "clay.drafting_areas.no_symlinks"
  test "rm_rf doesn't report a link made after the delete as a folder it couldn't empty", %{
    project: p,
    outside: outside
  } do
    linkers =
      for n <- 1..4,
          do: start_supervised!({Task, fn -> link_when_gone(p.dir, outside) end}, id: {:link, n})

    result = Clay.SafePath.rm_rf(p.dir)

    for linker <- linkers do
      ref = Process.monitor(linker)
      send(linker, :stop)
      assert_receive {:DOWN, ^ref, :process, ^linker, _}
    end

    assert result in [:ok, {:error, :link}]
    assert File.ls!(outside) == ["secret.txt"]
    assert File.read!(Path.join(outside, "secret.txt")) == "outside"
  end

  test "fails closed for malformed paths and non-directory components", %{project: p} do
    for path <- [nil, 12, "nested/file.txt/child", <<0>>] do
      assert :error = Projects.safe_path(p, path)
    end
  end

  defp link_when_gone(dir, outside) do
    receive do
      :stop -> :ok
    after
      0 ->
        case File.ln_s(outside, dir) do
          :ok -> :ok
          {:error, _} -> link_when_gone(dir, outside)
        end
    end
  end

  # Waits until the delete has removed a subfolder, then swaps every one still there for a
  # link to its twin outside. Returns how many it swapped.
  defp swap_once_started(base, names, deadline) do
    draft = Path.join(base, "draft")

    cond do
      Enum.any?(names, &(not File.dir?(Path.join(draft, &1), [:raw]))) ->
        Enum.count(names, &swap(base, &1))

      System.monotonic_time(:millisecond) > deadline ->
        0

      true ->
        swap_once_started(base, names, deadline)
    end
  end

  defp swap(base, name) do
    folder = Path.join([base, "draft", name])

    with {:ok, %{type: :directory}} <- File.lstat(folder, [:raw]),
         :ok <- File.rename(folder, Path.join(base, "aside-" <> name)),
         :ok <- File.ln_s(Path.join([base, "outside", name]), folder) do
      true
    else
      _ -> false
    end
  end
end
