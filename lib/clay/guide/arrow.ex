defmodule Clay.Guide.Arrow do
  @moduledoc """
  Red arrows for the guide's pictures: an STL per length, along +Z from its
  tail at the origin to its tip at z = length, and the matrix that lays one
  along a direction.
  """

  @sides 24

  @doc """
  The arrow STL for `length` mm (rounded to 2 mm, at least 8) in `dir`,
  written once. Returns `{path, length}`.
  """
  @spec stl(Path.t(), number()) :: {Path.t(), number()}
  def stl(dir, length) do
    len = max(8, round(length / 2) * 2)
    path = Path.join(dir, "arrow_#{len}.stl")

    unless File.regular?(path) do
      File.mkdir_p!(dir)
      tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp, ascii(len))
      File.rename!(tmp, path)
    end

    {path, len}
  end

  @doc "Shaft radius for an arrow of `len` mm."
  def radius(len), do: max(0.8, len * 0.045)

  defp ascii(len) do
    r = radius(len)
    head_r = r * 2.6
    head = min(len * 0.45, r * 6.5)
    shaft = len - head

    ring = fn radius, z ->
      for i <- 0..(@sides - 1) do
        a = 2 * :math.pi() * i / @sides
        {radius * :math.cos(a), radius * :math.sin(a), z}
      end
    end

    bottom = ring.(r, 0.0)
    top = ring.(r, shaft)
    collar = ring.(head_r, shaft)
    tip = {0.0, 0.0, len * 1.0}
    centre0 = {0.0, 0.0, 0.0}
    centre1 = {0.0, 0.0, shaft}

    tris =
      for i <- 0..(@sides - 1), j = rem(i + 1, @sides), reduce: [] do
        acc ->
          [b0, b1] = [Enum.at(bottom, i), Enum.at(bottom, j)]
          [t0, t1] = [Enum.at(top, i), Enum.at(top, j)]
          [c0, c1] = [Enum.at(collar, i), Enum.at(collar, j)]

          acc ++
            [
              {centre0, b1, b0},
              {b0, b1, t1},
              {b0, t1, t0},
              {centre1, c1, c0},
              {c0, c1, tip}
            ]
      end

    facets = Enum.map(tris, fn {a, b, c} -> facet(a, b, c) end)
    ["solid arrow\n", facets, "endsolid arrow\n"]
  end

  defp facet(a, b, c) do
    n = normal(a, b, c)

    [
      "facet normal ",
      vec(n),
      "\n outer loop\n",
      Enum.map([a, b, c], &["  vertex ", vec(&1), "\n"]),
      " endloop\nendfacet\n"
    ]
  end

  defp normal({ax, ay, az}, {bx, by, bz}, {cx, cy, cz}) do
    {ux, uy, uz} = {bx - ax, by - ay, bz - az}
    {vx, vy, vz} = {cx - ax, cy - ay, cz - az}
    {nx, ny, nz} = {uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx}
    l = :math.sqrt(nx * nx + ny * ny + nz * nz)
    if l == 0, do: {0.0, 0.0, 1.0}, else: {nx / l, ny / l, nz / l}
  end

  defp vec({x, y, z}),
    do: Enum.map_join([x, y, z], " ", &:erlang.float_to_binary(&1 * 1.0, decimals: 5))

  @doc """
  Row-major matrix that puts an arrow's tail at `tail` pointing along unit
  vector `u`.
  """
  @spec matrix([number()], [number()]) :: [float()]
  def matrix([px, py, pz], [ux, uy, uz] = u) do
    a = if abs(uz) < 0.9, do: [0.0, 0.0, 1.0], else: [1.0, 0.0, 0.0]
    [v1x, v1y, v1z] = unit(cross(a, u))
    [v2x, v2y, v2z] = cross(u, [v1x, v1y, v1z])

    Enum.map(
      [v1x, v2x, ux, px, v1y, v2y, uy, py, v1z, v2z, uz, pz, 0, 0, 0, 1],
      &(&1 * 1.0)
    )
  end

  defp cross([a1, a2, a3], [b1, b2, b3]),
    do: [a2 * b3 - a3 * b2, a3 * b1 - a1 * b3, a1 * b2 - a2 * b1]

  defp unit(v) do
    l = :math.sqrt(Enum.sum(Enum.map(v, &(&1 * &1))))
    Enum.map(v, &(&1 / l))
  end
end
