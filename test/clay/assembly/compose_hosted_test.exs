defmodule Clay.Assembly.ComposeHostedTest do
  # A hosted worker carves under hosted Clay's mesh cap. Hosted is global
  # configuration, so this runs alone.
  # shared: application config hosted, role is global
  use Clay.DataCase, async: false
  @moduletag area: :geometry

  alias Clay.Assembly
  alias Clay.Storage.Archive

  @moduletag :openscad

  setup do
    config = Application.get_all_env(:clay)

    dir =
      Path.join(
        System.tmp_dir!(),
        "clay-compose-hosted-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(dir, ".clay"))
    Application.put_env(:clay, :hosted, true)
    Application.put_env(:clay, :role, :worker)

    on_exit(fn ->
      if not Keyword.has_key?(config, :role), do: Application.delete_env(:clay, :role)
      Application.put_all_env(clay: config)
      Clay.TestTasks.settle_and_rm_rf!(dir)
    end)

    %{dir: dir}
  end

  test "a body over the mesh cap fails as too big to carve, and writes no final STL", %{
    dir: dir
  } do
    # 1,000,001 copies of one triangle: a 50.0 MB STL, just over the 50 MB cap.
    triangle =
      for x <- [0, 0, 0, 0, 0, 0, 10, 0, 0, 0, 10, 0],
          into: <<>>,
          do: <<x * 1.0::little-float-32>>

    count = 1_000_001

    File.write!(Path.join(dir, "scan.stl"), [
      String.duplicate(" ", 80),
      <<count::little-32>>,
      :binary.copy(triangle <> <<0::little-16>>, count)
    ])

    project =
      scene!(dir, %{
        "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 5, "h" => 3}
      })

    assert {:error, failed} = Assembly.render(project, views: false)
    assert failed == %{"scan" => "The Scan is too big to carve in hosted Clay (50.0 MB)."}
    refute File.exists?(Path.join(dir, ".clay/out/objects/scan.stl"))
  end

  test "the largest scan hosted Clay carves still checkpoints under the mirror's 100 MB cap", %{
    dir: dir
  } do
    # Measured when carves came: the scan and its render pack to 41.7 MB, and
    # carved, with the uncut body kept beside them, to 62.7 MB.
    File.write!(Path.join(dir, "scan.stl"), scan(1000, 499))
    assert File.stat!(Path.join(dir, "scan.stl")).size == 49_900_084

    project =
      scene!(dir, %{
        "source" => %{"type" => "primitive", "shape" => "cylinder", "d" => 6, "h" => 10},
        "transform" => %{"translate" => [0, 0, 75]}
      })

    assert {:ok, _} = Assembly.render(project, views: false)
    assert File.regular?(Path.join(dir, ".clay/out/objects/scan.body.stl"))

    checkpoint = "#{dir}.tar.zst"
    on_exit(fn -> File.rm(checkpoint) end)
    assert {:ok, %{size: size}} = Archive.pack(dir, checkpoint)
    assert size < 100_000_000
  end

  # A mesh part, scan.stl, carved by one hole with `hole`'s fields.
  defp scene!(dir, hole) do
    objects = [
      %{
        "id" => "scan",
        "name" => "Scan",
        "role" => "part",
        "source" => %{"type" => "mesh", "file" => "scan.stl"}
      },
      Map.merge(
        %{
          "id" => "scan_hole",
          "name" => "Hole",
          "role" => "volume",
          "volume" => %{"kind" => "carve"},
          "parent" => "scan"
        },
        hole
      )
    ]

    File.write!(
      Path.join(dir, ".clay/scene.json"),
      Jason.encode!(%{"version" => 1, "objects" => objects})
    )

    %Clay.Project{slug: "zt_compose_hosted", dir: dir, title: "test"}
  end

  # A closed scan of 2 * m * rings triangles round a 40 mm ball standing on
  # z = 0, as a scanner writes one: real normals, and every corner noisy at
  # full float precision and shared by its six neighbours. It packs to 42% of
  # its size, about what knob_scan.stl does.
  defp scan(m, rings) do
    {rows, _} =
      Enum.map_reduce(1..rings, :rand.seed_s(:exsss, 7), fn i, rand ->
        t = :math.pi() * i / (rings + 1)

        Enum.map_reduce(0..(m - 1), rand, fn j, rand ->
          p = 2 * :math.pi() * j / m
          {u, rand} = :rand.uniform_s(rand)
          r = 40 + 2 * :math.sin(5 * t) * :math.cos(3 * p) + 0.04 * (u - 0.5)

          {{r * :math.sin(t) * :math.cos(p), r * :math.sin(t) * :math.sin(p),
            40 + r * :math.cos(t)}, rand}
        end)
      end)

    turn = fn [v | rest] -> rest ++ [v] end
    top = List.duplicate({0.0, 0.0, 80.0}, m)
    bottom = List.duplicate({0.0, 0.0, 0.0}, m)
    last = List.last(rows)

    bands =
      for [a, c] <- Enum.chunk_every(rows, 2, 1, :discard),
          {a, b, c, d} <- Enum.zip([a, turn.(a), c, turn.(c)]),
          triangle <- [{a, c, b}, {b, c, d}],
          do: triangle

    triangles =
      Enum.zip([top, hd(rows), turn.(hd(rows))]) ++
        bands ++ Enum.zip([bottom, turn.(last), last])

    [String.duplicate(" ", 80), <<length(triangles)::little-32>>, Enum.map(triangles, &facet/1)]
  end

  defp facet({a, b, c}) do
    {ux, uy, uz} = minus(b, a)
    {vx, vy, vz} = minus(c, a)
    {nx, ny, nz} = {uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx}
    l = :math.sqrt(nx * nx + ny * ny + nz * nz)
    normal = f32({nx / l, ny / l, nz / l})
    <<normal::binary, f32(a)::binary, f32(b)::binary, f32(c)::binary, 0::little-16>>
  end

  defp minus({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
  defp f32({x, y, z}), do: <<x::little-float-32, y::little-float-32, z::little-float-32>>
end
