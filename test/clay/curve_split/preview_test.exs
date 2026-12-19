defmodule Clay.CurveSplit.PreviewTest do
  # Generating for real: `clay-py curve-split` on a snowman (a head fused to a body at a
  # neck crease) inside a Clay.Jobs job, as the panel's Continue runs it.
  # shared: application config plugins_dir is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry

  alias Clay.{Assembly, Chat, Jobs, Project, Scene}
  alias Clay.CurveSplit.Preview

  @moduletag :clay_py
  @moduletag timeout: to_timeout(minute: 3)

  # Two spheres, unioned by manifold3d: about 2,300 faces, closed, a crease at the neck.
  @snowman """
  import sys
  import manifold3d as mf, numpy as np, trimesh
  body = mf.Manifold.sphere(10, 48).translate([0, 0, 10])
  head = mf.Manifold.sphere(6, 48).translate([0, 0, 24])
  m = (body + head).to_mesh()
  t = trimesh.Trimesh(np.asarray(m.vert_properties)[:, :3], np.asarray(m.tri_verts), process=False)
  t.export(sys.argv[1])
  """
  @head [0, 0, 30]
  @fit %{"press" => 0.05, "slip" => 0.2, "free" => 0.4, "source" => "default"}
  @printer %{"id" => "x1c", "title" => "Bambu Lab X1C", "usable" => [256, 256, 256]}

  setup_all do
    original = Application.fetch_env!(:clay, :plugins_dir)

    registry =
      Path.join(System.tmp_dir!(), "clay-preview-registry-#{System.unique_integer([:positive])}")

    File.cp_r!(original, registry)
    File.cp_r!(Path.expand("plugins/curve_split"), Path.join(registry, "curve_split"))
    Application.put_env(:clay, :plugins_dir, registry)
    Clay.Plugins.Registry.reload()

    on_exit(fn ->
      Application.put_env(:clay, :plugins_dir, original)
      Clay.Plugins.Registry.reload()
      File.rm_rf!(registry)
    end)

    snowman = Path.join(registry, "snowman.stl")
    py = Application.fetch_env!(:clay, :py_project)

    {_, 0} =
      System.cmd(
        "uv",
        [
          "run",
          "--offline",
          "--frozen",
          "--quiet",
          "--project",
          py,
          "python",
          "-c",
          @snowman,
          snowman
        ],
        stderr_to_stdout: true
      )

    %{snowman: snowman}
  end

  setup %{snowman: snowman} do
    unique = "#{System.pid()}_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "clay-curve-split-preview-#{unique}")
    File.mkdir_p!(Path.join(dir, ".clay"))
    on_exit(fn -> Clay.TestTasks.settle_and_rm_rf!(dir) end)

    project = %Project{slug: "zt_split_#{unique}", dir: dir, title: "Snowman"}
    stl = Assembly.stl_path(project, "snow")
    File.mkdir_p!(Path.dirname(stl))
    File.cp!(snowman, stl)

    File.cp!(stl, Path.join(dir, "snow-source.stl"))

    scene =
      Scene.from_map(%{
        "version" => 1,
        "objects" => [
          %{
            "id" => "snow",
            "role" => "part",
            "source" => %{"type" => "mesh", "file" => "snow-source.stl"}
          }
        ]
      })

    assert :ok = Scene.save(project, scene)

    %{project: project}
  end

  # Preview.run as the panel calls it, with a stand-in for the Oban queue that runs the job
  # once it is inserted.
  defp generate(project, params, opts \\ []) do
    test = self()

    queue =
      Task.async(fn ->
        Chat.subscribe(Project.key(project))
        send(test, :queue_ready)

        receive do
          {:job, %{kind: "curve_split", status: :running}} -> Oban.drain_queue(queue: :pipeline)
        after
          to_timeout(second: 30) -> :no_job
        end
      end)

    assert_receive :queue_ready

    opts = Keyword.merge([name: "Snowman", fit: @fit, printer: @printer], opts)
    result = Task.async(fn -> Preview.run(project, "snow", params, opts) end)
    {Task.await(result, to_timeout(minute: 2)), Task.await(queue, to_timeout(minute: 2))}
  end

  test "Continue's round trip: the result, its files, its URL and the job's stages", %{
    project: project
  } do
    Chat.subscribe(Project.key(project))
    params = %{"seeds" => [%{"at" => @head}], "taper" => 10, "fit" => "slip", "tolerance" => 0}

    assert {{:ok, preview}, %{success: 1}} = generate(project, params)
    assert %{base: base, result: result, request: ^params} = preview

    assert %{"ok" => true, "key" => key, "reused" => false, "dir" => folder} = result
    assert folder |> Path.basename() == key
    assert Path.dirname(folder) |> Path.basename() == "snow"

    for f <- ~w(piece.bin caps.bin field.bin result.json),
        do: assert(File.regular?(Path.join(folder, f)), "#{f} is missing")

    # One byte per STL face, 1 on the piece: the head, above the neck.
    piece = File.read!(Path.join(folder, "piece.bin"))
    assert byte_size(piece) == faces(Assembly.stl_path(project, "snow"))
    assert result["piece"]["count"] == piece |> :binary.bin_to_list() |> Enum.sum()
    assert result["piece"]["count"] > 0 and result["piece"]["share"] < 0.5
    assert [%{"primary" => true, "added" => false, "points" => [_ | _]}] = result["seams"]
    assert length(result["stops"]) == 6
    assert %{"fill" => "bulge", "plug_on" => _} = result["auto"]
    assert Enum.any?(result["checks"], &(&1["code"] == "fits" and &1["ok"]))

    # The viewer fetches the files on the project's file route.
    assert base == "/files/#{Project.key(project)}/.clay/out/curve_split/snow/#{key}/"

    # The request file is gone; the job said where it was, then that it was done, and its
    # row is gone from the job list.
    assert Path.wildcard(Path.join(Preview.dir(project, "snow"), ".request-*")) == []
    assert_received {:job, %{kind: "curve_split", stage: "Finding the seam"}}
    assert_received {:job, %{kind: "curve_split", stage: "Room for a plug"}}
    assert_received {:job, %{kind: "curve_split", status: :done, message: "Generated the cut"}}
    assert Jobs.list(Project.key(project)) == []
  end

  test "unavailable capture regenerates while retained bytes survive overlay eviction", %{
    project: project
  } do
    params = &%{"seeds" => [%{"at" => @head}], "fill" => "planar", "taper" => &1}

    {{:ok, %{result: first}}, _} = generate(project, params.(10))
    {{:ok, %{result: again}}, _} = generate(project, params.(10))
    refute again["reused"]
    refute again["candidate"]["id"] == first["candidate"]["id"]
    candidate = first["candidate"]

    retained =
      Map.new(
        candidate["assets"],
        &{&1["file"], File.read!(Path.join(candidate["dir"], &1["file"]))}
      )

    preview_dir = Preview.dir(project, "snow")
    File.touch!(Path.join(preview_dir, first["key"]), 1)

    for n <- 1..2 do
      folder = Path.join(preview_dir, "newer-#{n}")
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "result.json"), "{}")
      File.touch!(folder, 2 + n)
    end

    {{:ok, _}, _} = generate(project, params.(20))

    kept =
      project
      |> Preview.dir("snow")
      |> File.ls!()
      |> Enum.reject(&String.starts_with?(&1, "."))

    assert length(kept) == 3
    refute first["key"] in kept
    assert candidate["capture_status"] == "unavailable"

    for {file, bytes} <- retained,
        do: assert(File.read!(Path.join(candidate["dir"], file)) == bytes)

    assert File.ls!(Project.path(project, "cut_candidates/attempts")) == []
  end

  test "a refusal comes back as the result, with its text", %{project: project} do
    assert {{:ok, %{result: result}}, _} =
             generate(project, %{"seeds" => [%{"at" => [0, -40, 20]}]})

    assert %{"ok" => false, "refusal" => %{"code" => "far_point", "text" => "A seed is " <> _}} =
             result
  end

  # Cancel is the waiting process going (cancel_async, a closed page).
  test "the waiter going while the CLI runs stops it; the job ends quietly", %{project: project} do
    Chat.subscribe(Project.key(project))
    waiter = Task.async(fn -> Preview.run(project, "snow", %{"seeds" => [%{"at" => @head}]}) end)
    queue = Task.async(fn -> drain() end)

    assert_receive {:job, %{kind: "curve_split", stage: "Finding the seam"}}, 15_000
    Task.shutdown(waiter, :brutal_kill)

    assert %{success: 1} = Task.await(queue, to_timeout(second: 30))
    assert_received {:job, %{kind: "curve_split", status: :done, message: "Cancelled"}}
    assert Path.wildcard(Path.join(Preview.dir(project, "snow"), "*/result.json")) == []
    assert Path.wildcard(Project.path(project, "cut_candidates/attempts/*")) == []
    assert Path.wildcard(Project.path(project, "cut_candidates/bundles/*/bundle.json")) == []
  end

  test "a waiter gone before the job starts: the CLI never runs", %{project: project} do
    Chat.subscribe(Project.key(project))
    waiter = Task.async(fn -> Preview.run(project, "snow", %{"seeds" => [%{"at" => @head}]}) end)
    Oban.Testing.assert_enqueued([repo: Clay.Repo, worker: Jobs.Worker, queue: :pipeline], 5_000)
    Task.shutdown(waiter, :brutal_kill)

    assert %{success: 1} = drain()
    assert_received {:job, %{kind: "curve_split", status: :done, message: "Cancelled"}}
    refute_received {:job, %{kind: "curve_split", stage: "Finding the seam"}}
    refute File.exists?(Preview.dir(project, "snow"))
    refute File.exists?(Project.path(project, "cut_candidates/attempts"))
  end

  test "a part that hasn't rendered has no preview, and no job", %{project: project} do
    assert {:error, "Ghost hasn't rendered yet" <> _} =
             Preview.run(project, "ghost", %{"seeds" => [%{"at" => @head}]}, name: "Ghost")
  end

  test "a preview folder that leads out of the project is refused, with no job", %{
    project: project
  } do
    outside = Path.join(System.tmp_dir!(), "clay-curve-split-outside-#{System.unique_integer()}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    File.mkdir_p!(Path.join(project.dir, ".clay/out"))
    File.ln_s!(outside, Path.join(project.dir, ".clay/out/curve_split"))

    assert {:error, "snow's preview folder leads out" <> _} =
             Preview.run(project, "snow", %{"seeds" => [%{"at" => @head}]})

    assert File.ls!(outside) == []
    assert Jobs.list(Project.key(project)) == []
  end

  defp drain do
    Oban.Testing.assert_enqueued([repo: Clay.Repo, worker: Jobs.Worker, queue: :pipeline], 5_000)
    Oban.drain_queue(queue: :pipeline)
  end

  defp faces(stl) do
    case File.read!(stl) do
      <<_header::binary-size(80), n::little-32, _::binary>> = bin
      when byte_size(bin) == 84 + 50 * n ->
        n

      text ->
        text |> String.split("facet normal") |> length() |> Kernel.-(1)
    end
  end
end
