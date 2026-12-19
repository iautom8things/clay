defmodule Clay.Scene.Math do
  @moduledoc """
  4x4 transform math for scenes, following docs/SCENES.md.

  Matrices are 16 floats, row-major. A transform
  `%{"translate" => [x, y, z], "rotate" => [rx, ry, rz]}` (degrees) is
  `T · Rz · Ry · Rx`, which is exactly OpenSCAD's `translate(t) rotate(r)`.
  Missing keys mean zero.
  """

  @type matrix :: [float()]
  @type vec3 :: [number()]
  @type transform :: %{optional(String.t()) => vec3()}

  @deg :math.pi() / 180
  @zero [0.0, 0.0, 0.0]

  @spec identity() :: matrix()
  def identity,
    do: [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0]

  @doc "`a · b`: applies `b` first, then `a`."
  @spec multiply(matrix(), matrix()) :: matrix()
  def multiply(a, b) do
    a = List.to_tuple(a)
    b = List.to_tuple(b)

    for r <- 0..3, c <- 0..3 do
      elem(a, 4 * r) * elem(b, c) + elem(a, 4 * r + 1) * elem(b, 4 + c) +
        elem(a, 4 * r + 2) * elem(b, 8 + c) + elem(a, 4 * r + 3) * elem(b, 12 + c) + 0.0
    end
  end

  @doc "Inverse of an affine matrix (bottom row `0 0 0 1`). Raises when it is singular or projective."
  @spec invert(matrix()) :: matrix()
  def invert([a, b, c, tx, d, e, f, ty, g, h, i, tz, p0, p1, p2, p3] = m) do
    unless close?([p0, p1, p2, p3], [0, 0, 0, 1]),
      do: raise(ArgumentError, "not an affine matrix: #{inspect(m)}")

    # 3x3 inverse by the adjugate, then the translation is -A⁻¹·t.
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    if abs(det) < 1.0e-12, do: raise(ArgumentError, "singular matrix: #{inspect(m)}")

    [r00, r01, r02, r10, r11, r12, r20, r21, r22] =
      Enum.map(
        [
          e * i - f * h,
          c * h - b * i,
          b * f - c * e,
          f * g - d * i,
          a * i - c * g,
          c * d - a * f,
          d * h - e * g,
          b * g - a * h,
          a * e - b * d
        ],
        &(&1 / det)
      )

    [
      r00,
      r01,
      r02,
      -(r00 * tx + r01 * ty + r02 * tz),
      r10,
      r11,
      r12,
      -(r10 * tx + r11 * ty + r12 * tz),
      r20,
      r21,
      r22,
      -(r20 * tx + r21 * ty + r22 * tz),
      0.0,
      0.0,
      0.0,
      1.0
    ]
  end

  @doc "Matrix of `%{\"translate\" => .., \"rotate\" => ..}`: `T · Rz · Ry · Rx`. `nil` is the identity."
  @spec from_transform(transform() | nil) :: matrix()
  def from_transform(nil), do: identity()

  def from_transform(transform) when is_map(transform) do
    [x, y, z] = vec(transform, "translate")
    [ax, ay, az] = Enum.map(vec(transform, "rotate"), &(&1 * @deg))
    {sx, cx} = {:math.sin(ax), :math.cos(ax)}
    {sy, cy} = {:math.sin(ay), :math.cos(ay)}
    {sz, cz} = {:math.sin(az), :math.cos(az)}

    [
      cz * cy,
      cz * sy * sx - sz * cx,
      cz * sy * cx + sz * sx,
      x,
      sz * cy,
      sz * sy * sx + cz * cx,
      sz * sy * cx - cz * sx,
      y,
      -sy,
      cy * sx,
      cy * cx,
      z,
      0.0,
      0.0,
      0.0,
      1.0
    ]
  end

  @doc """
  Splits a rigid matrix back into `%{"translate", "rotate"}`, with the Euler
  angles OpenSCAD's `rotate([rx, ry, rz])` needs. `ry` is in [-90, 90] and the
  others in (-180, 180]. At gimbal lock (`ry` = ±90) only `rx - rz` or `rx + rz`
  is defined, so `rz` is 0. Values are rounded to 1e-6.
  """
  @spec decompose(matrix()) :: %{String.t() => [float()]}
  def decompose([r00, r01, r02, tx, r10, r11, r12, ty, r20, _r21, _r22, tz | _]) do
    # rz first, then rx and ry from Rz(rz)ᵀ·R = Ry·Rx. Near gimbal lock, where
    # cos(ry) is tiny, this stays exact; atan2(r21, r22) would amplify noise.
    rz = if abs(r00) + abs(r10) < 1.0e-9, do: 0.0, else: :math.atan2(r10, r00)
    {s, c} = {:math.sin(rz), :math.cos(rz)}
    rx = :math.atan2(s * r02 - c * r12, c * r11 - s * r01)
    ry = :math.atan2(-r20, c * r00 + s * r10)

    %{
      "translate" => Enum.map([tx, ty, tz], &clean/1),
      "rotate" => Enum.map([rx, ry, rz], &clean_angle(&1 / @deg))
    }
  end

  @doc "Linear interpolation of translate and rotate, componentwise. Missing keys are zero."
  @spec lerp_transform(transform() | nil, transform() | nil, number()) :: %{
          String.t() => [float()]
        }
  def lerp_transform(a, b, t) do
    Map.new(["translate", "rotate"], fn key ->
      {key, Enum.zip_with(vec(a, key), vec(b, key), fn p, q -> p + (q - p) * t end)}
    end)
  end

  @spec transform_point(matrix(), vec3()) :: [float()]
  def transform_point([a, b, c, tx, d, e, f, ty, g, h, i, tz | _], [x, y, z]) do
    [a * x + b * y + c * z + tx, d * x + e * y + f * z + ty, g * x + h * y + i * z + tz]
  end

  @doc "Whether two matrices (or any number lists) agree within `tol`."
  @spec close?([number()], [number()], number()) :: boolean()
  def close?(a, b, tol \\ 1.0e-9) do
    length(a) == length(b) and Enum.all?(Enum.zip(a, b), fn {p, q} -> abs(p - q) <= tol end)
  end

  defp vec(nil, _key), do: @zero

  defp vec(map, key) do
    case Map.get(map, key) do
      [_, _, _] = v -> Enum.map(v, &(&1 * 1.0))
      _ -> @zero
    end
  end

  defp clean(v) do
    r = Float.round(v * 1.0, 6)
    if r == 0.0, do: 0.0, else: r
  end

  defp clean_angle(deg) do
    a = clean(deg)
    if a == -180.0, do: 180.0, else: a
  end
end
