defmodule Clay.Storage.ArchiveTest do
  # shared: application config hosted, role is global
  use Clay.TestCase, async: false
  @moduletag area: :storage
  setup do
    Clay.Test.Hosted.put_env(:history_thumbnails, true)
    :ok
  end

  @moduletag :integration
  alias Clay.Storage.Archive
  alias Clay.{MCP, Project, Scene}
  @moduletag :tmp_dir

  test "same file content and modes give the same digest despite mtimes", %{tmp_dir: directory} do
    source = Path.join(directory, "source")
    File.mkdir_p!(source)
    file = Path.join(source, "main.scad")
    File.write!(file, "cube(10);")
    {:ok, first} = Archive.pack(source, Path.join(directory, "first.tar.zst"))
    File.touch!(file, 1)
    {:ok, second} = Archive.pack(source, Path.join(directory, "second.tar.zst"))
    assert first.sha256 == second.sha256
  end

  test "of .clay/out only the view set is packed; Codex's scratch stays out", %{
    tmp_dir: directory
  } do
    source = Path.join(directory, "source")

    files =
      ~w(main.scad .clay/scene.json .clay/out/scene.json .clay/out/card.png
         .clay/out/objects/box.stl .clay/out/objects/box.json .clay/out/negative/a__1.stl
         .clay/out/negative/a__1.json .clay/out/model.stl .clay/out/views.png
         .clay/out/looks/1.png .clay/out/renders/x.png .clay/out/mechanics/report.json
         .clay/out/fit/pair.stl .clay/out/printability/box/report.json .clay/out/gen/box.scad
         .clay/out/variants/1.png .clay/out/thumbs/work_1/thumb.png .clay/out/scene.json.1.tmp
         .clay/out/objects/box.stl.7.tmp.stl .clay/out/negative/a__1.stl.8.tmp.stl
         .clay/codex/clay-thread .clay/codex/tmp/arg0/x .clay/codex/.tmp/plugins/y
         .clay/codex/shell_snapshots/1.sh .clay/plugins/runs/1/out.stl .clay/frames/1.png)

    for file <- files do
      path = Path.join(source, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, file)
    end

    {:ok, %{path: path}} = Archive.pack(source, Path.join(directory, "checkpoint.tar.zst"))

    {:ok, %{files: packed}} =
      Clay.Storage.CheckpointReader.read(File.read!(path), fn _ -> false end)

    assert packed |> Map.keys() |> Enum.sort() ==
             Enum.sort(~w(main.scad .clay/scene.json .clay/out/scene.json .clay/out/card.png
                 .clay/out/objects/box.stl .clay/out/objects/box.json .clay/out/negative/a__1.stl
                 .clay/out/negative/a__1.json .clay/codex/clay-thread
                 .clay/plugins/runs/1/out.stl))
  end

  test "packing rejects symlinks", %{tmp_dir: directory} do
    source = Path.join(directory, "source")
    File.mkdir_p!(source)
    File.ln_s!("/etc/passwd", Path.join(source, "linked"))

    assert {:error, {:archive, message}} =
             Archive.pack(source, Path.join(directory, "checkpoint.tar.zst"))

    assert message =~ "link or special file"
  end

  for {name, type} <- [
        {"../escape", "file"},
        {"/absolute", "file"},
        {"linked", "symlink"},
        {"linked", "hardlink"},
        {"device", "device"}
      ] do
    test "unpacking rejects #{name} #{type} before extracting", %{tmp_dir: directory} do
      raw = Path.join(directory, "bad.tar")

      script = """
      import tarfile, sys, io
      with tarfile.open(sys.argv[1], 'w') as archive:
          good = tarfile.TarInfo('good'); good.size = 1
          archive.addfile(good, io.BytesIO(b'x'))
          bad = tarfile.TarInfo(sys.argv[2])
          kind = sys.argv[3]
          if kind == 'symlink': bad.type = tarfile.SYMTYPE; bad.linkname = '/etc/passwd'
          elif kind == 'hardlink': bad.type = tarfile.LNKTYPE; bad.linkname = 'good'
          elif kind == 'device': bad.type = tarfile.CHRTYPE
          archive.addfile(bad)
      """

      assert {_, 0} = System.cmd("python3", ["-c", script, raw, unquote(name), unquote(type)])
      archive = raw <> ".zst"
      assert {_, 0} = System.cmd("zstd", ["-q", raw, "-o", archive])
      destination = Path.join(directory, "restored")
      assert {:error, {:archive, message}} = Archive.unpack(archive, destination)
      assert message =~ "unsafe checkpoint entry"
      refute File.exists?(destination)
    end
  end

  test "hosted control and gateway refuse pack and unpack", %{tmp_dir: directory} do
    original = for key <- [:hosted, :role], do: {key, Application.fetch_env(:clay, key)}

    on_exit(fn ->
      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:clay, key, value)
          :error -> Application.delete_env(:clay, key)
        end
      end
    end)

    Application.put_env(:clay, :hosted, true)

    for role <- [:control, :gateway] do
      Application.put_env(:clay, :role, role)

      assert {:error, "File processing requires the Clay worker"} =
               Archive.unpack("missing", directory)

      assert {:error, "File processing requires the Clay worker"} =
               Archive.pack(directory, "missing")
    end
  end

  # A mesh plugin's output stays in its run folder and the scene points there,
  # so a restored checkpoint must hold it; the run's input and scratch can go.
  @tag :openscad
  @tag timeout: to_timeout(minute: 5)
  test "plugin run outputs are kept, without the run's input or scratch", %{tmp_dir: tmp} do
    Clay.Test.WorkerTools.bake_python!()
    Clay.Test.WorkerTools.worker_env!(Path.join(tmp, "settings.json"))
    on_exit(fn -> Clay.History.settle() end)

    source = Path.join(tmp, "project")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "wedge.stl"), wedge_stl())
    project = %Project{slug: "wedge", dir: source}
    actor = %MCP.WorkerActor{project: project}
    call = &MCP.Tools.call(&1, Map.put(&2, "render", false), Project.key(project), actor)

    assert %{isError: false} =
             call.("add_object", %{
               "id" => "wedge",
               "role" => "part",
               "source" => %{"type" => "mesh", "file" => "wedge.stl"}
             })

    assert %{isError: false} =
             call.("plugin_run", %{"plugin" => "mirror", "inputs" => %{"object" => "wedge"}})

    %{"file" => ".clay/plugins/runs/" <> output} = Scene.get(Scene.load(project), "wedge").source
    [run, "out", file] = Path.split(output)
    runs = Project.path(project, "plugins/runs/#{run}")
    assert File.dir?(Path.join(runs, "in"))

    {:ok, _} = Archive.pack(source, Path.join(tmp, "checkpoint.tar.zst"))
    restored = Path.join(tmp, "restored")
    :ok = Archive.unpack(Path.join(tmp, "checkpoint.tar.zst"), restored)
    kept = Path.join(restored, ".clay/plugins/runs/#{run}")

    assert File.regular?(Path.join(kept, "run.json"))

    assert File.read!(Path.join(kept, "out/#{file}")) ==
             File.read!(Path.join(runs, "out/#{file}"))

    refute File.exists?(Path.join(kept, "in"))
    refute File.exists?(Path.join(kept, "work"))

    project = %{project | dir: restored}

    assert %{isError: false} =
             MCP.Tools.call("render", %{}, Project.key(project), %MCP.WorkerActor{
               project: project
             })

    assert %{"objects" => [%{"id" => "wedge"} | _]} =
             restored |> Path.join(".clay/out/scene.json") |> File.read!() |> Jason.decode!()
  end

  # A closed triangular prism, 20 x 10 x 5 mm, in ASCII STL.
  defp wedge_stl do
    v = %{a: "0 0 0", b: "20 0 0", c: "0 10 0", d: "0 0 5", e: "20 0 5", f: "0 10 5"}

    faces = [
      [:a, :c, :b],
      [:d, :e, :f],
      [:a, :b, :e],
      [:a, :e, :d],
      [:b, :c, :f],
      [:b, :f, :e],
      [:c, :a, :d],
      [:c, :d, :f]
    ]

    facets =
      for face <- faces do
        "facet normal 0 0 0\nouter loop\n" <>
          Enum.map_join(face, "", &"vertex #{v[&1]}\n") <> "endloop\nendfacet\n"
      end

    "solid wedge\n#{facets}endsolid wedge\n"
  end
end
