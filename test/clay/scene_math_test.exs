defmodule Clay.SceneMathTest do
  use Clay.TestCase, async: true
  @moduletag area: :geometry
  @moduletag :integration

  alias Clay.Scene.Math

  @cube [10, 20, 5]

  defp close?(a, b, tol \\ 1.0e-9), do: Math.close?(a, b, tol)

  defp corners([x, y, z]), do: for(a <- [0, x], b <- [0, y], c <- [0, z], do: [a, b, c])

  describe "matches OpenSCAD" do
    @describetag :openscad
    @describetag :tmp_dir

    test "translate(t) rotate(r) is from_transform", %{tmp_dir: dir} do
      m = Math.from_transform(%{"translate" => [10, -5, 3], "rotate" => [30, 45, 60]})

      assert_same_corners(
        openscad_vertices(
          dir,
          "translate([10,-5,3]) rotate([30,45,60]) cube(#{inspect(@cube)});"
        ),
        Enum.map(corners(@cube), &Math.transform_point(m, &1))
      )
    end

    test "multmatrix takes our matrices row by row", %{tmp_dir: dir} do
      m = Math.from_transform(%{"translate" => [10, -5, 3], "rotate" => [30, 45, 60]})

      assert_same_corners(
        openscad_vertices(dir, "multmatrix(#{rows(m)}) cube(#{inspect(@cube)});"),
        Enum.map(corners(@cube), &Math.transform_point(m, &1))
      )
    end

    test "decompose gives angles OpenSCAD's rotate reproduces, gimbal lock included", %{
      tmp_dir: dir
    } do
      chain =
        [
          %{"translate" => [40, 0, 12], "rotate" => [0, 0, 135]},
          %{"translate" => [0, 8, 2.4], "rotate" => [-20, 10, 0]},
          %{"translate" => [3, 2, 1], "rotate" => [75, -130, 40]}
        ]
        |> Enum.map(&Math.from_transform/1)
        |> Enum.reduce(&Math.multiply(&2, &1))

      locked = Math.from_transform(%{"translate" => [1, 2, 3], "rotate" => [30, 90, 60]})

      for m <- [chain, locked] do
        %{"translate" => t, "rotate" => r} = Math.decompose(m)

        assert_same_corners(
          openscad_vertices(
            dir,
            "translate(#{inspect(t)}) rotate(#{inspect(r)}) cube(#{inspect(@cube)});"
          ),
          Enum.map(corners(@cube), &Math.transform_point(m, &1)),
          1.0e-4
        )
      end
    end
  end

  defp openscad_vertices(dir, code) do
    name = "cube_#{System.unique_integer([:positive])}"
    scad = Path.join(dir, name <> ".scad")
    stl = Path.join(dir, name <> ".stl")
    File.write!(scad, code)

    args = ["--backend=manifold", "--export-format=asciistl", "-o", stl, scad]

    {log, status} =
      System.cmd(Application.fetch_env!(:clay, :openscad), args, stderr_to_stdout: true)

    assert status == 0, log

    Regex.scan(~r/vertex\s+(\S+)\s+(\S+)\s+(\S+)/, File.read!(stl), capture: :all_but_first)
    |> Enum.map(fn xyz -> Enum.map(xyz, &(&1 |> Float.parse() |> elem(0))) end)
    |> Enum.uniq_by(fn xyz -> Enum.map(xyz, &Float.round(&1, 6)) end)
  end

  defp assert_same_corners(actual, expected, tol \\ 1.0e-6) do
    assert length(actual) == 8, "expected the 8 corners of a cube, got #{length(actual)} vertices"

    for p <- expected do
      assert Enum.any?(actual, &close?(&1, p, tol)),
             "no OpenSCAD vertex near #{inspect(p)}; got #{inspect(actual)}"
    end
  end

  defp rows(m), do: "[" <> (m |> Enum.chunk_every(4) |> Enum.map_join(",", &inspect/1)) <> "]"

  describe "from_transform/1" do
    test "rotates about X, then Y, then Z, then translates" do
      assert close?(
               Math.transform_point(Math.from_transform(%{"rotate" => [0, 0, 90]}), [1, 0, 0]),
               [0, 1, 0]
             )

      assert close?(
               Math.transform_point(Math.from_transform(%{"rotate" => [90, 0, 0]}), [0, 1, 0]),
               [0, 0, 1]
             )

      assert close?(
               Math.transform_point(Math.from_transform(%{"rotate" => [0, 90, 0]}), [0, 0, 1]),
               [1, 0, 0]
             )

      # X first: the X turn takes +Y to +Z, which the Z turn leaves alone.
      m = Math.from_transform(%{"translate" => [5, 0, 0], "rotate" => [90, 0, 90]})
      assert close?(Math.transform_point(m, [0, 1, 0]), [5, 0, 1])
    end

    test "missing keys are zero and nil is the identity" do
      assert Math.from_transform(nil) == Math.identity()
      assert Math.from_transform(%{}) == Math.identity()

      assert Math.transform_point(Math.from_transform(%{"translate" => [1, 2, 3]}), [0, 0, 0]) ==
               [1.0, 2.0, 3.0]
    end
  end

  describe "multiply/2 and invert/1" do
    test "multiply applies the right-hand matrix first" do
      t = Math.from_transform(%{"translate" => [10, 0, 0]})
      r = Math.from_transform(%{"rotate" => [0, 0, 90]})

      assert close?(Math.transform_point(Math.multiply(t, r), [1, 0, 0]), [10, 1, 0])
      assert close?(Math.transform_point(Math.multiply(r, t), [1, 0, 0]), [0, 11, 0])
      assert Math.multiply(Math.identity(), r) == r
    end

    test "invert undoes rigid and scaled matrices" do
      rigid = Math.from_transform(%{"translate" => [3, -7, 11], "rotate" => [15, -40, 170]})

      scaled =
        Math.multiply(rigid, [
          2.0,
          0.0,
          0.0,
          0.0,
          0.0,
          0.5,
          0.0,
          0.0,
          0.0,
          0.0,
          3.0,
          0.0,
          0.0,
          0.0,
          0.0,
          1.0
        ])

      for m <- [rigid, scaled] do
        assert close?(Math.multiply(m, Math.invert(m)), Math.identity())
        assert close?(Math.multiply(Math.invert(m), m), Math.identity())
      end
    end

    test "invert refuses singular and projective matrices" do
      flat = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0]
      assert_raise ArgumentError, ~r/singular/, fn -> Math.invert(flat) end

      projective = List.replace_at(Math.identity(), 14, 0.5)
      assert_raise ArgumentError, ~r/affine/, fn -> Math.invert(projective) end
    end
  end

  describe "decompose/1" do
    test "round trips angles in their canonical ranges" do
      for rx <- [-170, -90, -45, 0, 30, 120, 180],
          ry <- [-89, -60, -15, 0, 45, 80],
          rz <- [-179, -90, 0, 10, 90, 135, 180] do
        t = %{"translate" => [rx / 10, -ry / 3, rz * 2], "rotate" => [rx, ry, rz]}
        %{"translate" => t2, "rotate" => r2} = Math.decompose(Math.from_transform(t))

        assert close?(r2, [rx, ry, rz], 1.0e-6), "#{inspect(t)} decomposed to #{inspect(r2)}"
        assert close?(t2, t["translate"], 1.0e-6)
      end
    end

    test "near and at gimbal lock, the angles rebuild the same matrix" do
      for ry <- [90, -90, 89.9999, -89.9999, 89.99999999],
          {rx, rz} <- [{0, 0}, {30, 60}, {-120, 45}, {170, -170}] do
        m = Math.from_transform(%{"translate" => [1, 2, 3], "rotate" => [rx, ry, rz]})
        d = Math.decompose(m)

        assert close?(Math.from_transform(d), m, 1.0e-6),
               "ry=#{ry} rx=#{rx} rz=#{rz} -> #{inspect(d)}"

        assert_in_delta Enum.at(d["rotate"], 1), ry, 1.0e-4
      end

      # Exactly at the lock only rx ∓ rz is defined; rz is chosen as 0.
      assert %{"rotate" => [_, 90.0, +0.0]} =
               Math.decompose(Math.from_transform(%{"rotate" => [30, 90, 60]}))
    end

    test "near gimbal lock, float noise from composed matrices doesn't blow up" do
      # cos(ry) is 1.7e-6 here, so solving rx and rz each from entries that
      # small would turn 1e-10 of noise into 6e-5 of error.
      m = Math.from_transform(%{"translate" => [1, 2, 3], "rotate" => [30, 89.9999, 60]})

      noisy =
        m
        |> Enum.with_index()
        |> Enum.map(fn {v, i} ->
          if rem(i, 4) < 3 and i < 12, do: v + 1.0e-10 * (rem(i * 7, 5) - 2), else: v
        end)

      assert close?(Math.from_transform(Math.decompose(noisy)), noisy, 1.0e-8)
    end

    test "gives clean numbers" do
      m = Math.from_transform(%{"translate" => [0.1, 0, -0.0], "rotate" => [0, 0, -180]})
      # Compared as JSON because -0.0 == 0.0, and a "-0.0" in scene.json is noise.
      assert Jason.encode!(Math.decompose(m)) ==
               ~s({"rotate":[0.0,0.0,180.0],"translate":[0.1,0.0,0.0]})
    end
  end

  test "lerp_transform/3 interpolates each component and treats missing keys as zero" do
    a = %{"translate" => [0, 0, 10]}
    b = %{"translate" => [10, 0, 30], "rotate" => [0, 0, 90]}

    assert Math.lerp_transform(a, b, 0) == %{
             "translate" => [0.0, 0.0, 10.0],
             "rotate" => [0.0, 0.0, 0.0]
           }

    assert Math.lerp_transform(a, b, 0.5) == %{
             "translate" => [5.0, 0.0, 20.0],
             "rotate" => [0.0, 0.0, 45.0]
           }

    assert Math.lerp_transform(nil, b, 1) == %{
             "translate" => [10.0, 0.0, 30.0],
             "rotate" => [0.0, 0.0, 90.0]
           }
  end
end
