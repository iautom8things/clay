defmodule Clay.Hardware.Copies do
  @moduledoc """
  One mesh holding every copy of a hardware object, for pictures: `look`
  draws a hardware object with eight screws as one object (one legend entry,
  one highlight) instead of eight.
  """

  alias Clay.Scene.Math

  @doc """
  The path of a binary STL with `stl` placed at each of `matrices` (in
  `stl`'s frame), written beside `stl` and reused while `stl` and the
  matrices stay the same. Older merges of the same object are removed.
  """
  @spec merged(Path.t(), [Math.matrix()]) :: {:ok, Path.t()} | {:error, String.t()}
  def merged(stl, matrices) do
    with {:ok, data} <- File.read(stl),
         {:ok, triangles} <- triangles(data) do
      key =
        :crypto.hash(:sha256, [data, :erlang.term_to_binary(matrices)])
        |> Base.encode16(case: :lower)
        |> binary_part(0, 12)

      base = Path.rootname(stl)
      out = "#{base}.copies.#{key}.stl"

      unless File.regular?(out) do
        for old <- Path.wildcard("#{base}.copies.*.stl"), do: File.rm(old)
        body = for m <- matrices, t <- triangles, do: place(t, m)
        count = length(matrices) * length(triangles)
        tmp = "#{out}.#{System.unique_integer([:positive])}.tmp"
        File.write!(tmp, [String.duplicate(<<0>>, 80), <<count::little-32>>, body])
        File.rename!(tmp, out)
      end

      {:ok, out}
    else
      {:error, reason} when is_atom(reason) -> {:error, "#{stl}: #{:file.format_error(reason)}"}
      {:error, msg} -> {:error, msg}
    end
  end

  defp triangles(<<_header::binary-80, count::little-32, rest::binary>>)
       when byte_size(rest) == count * 50,
       do: {:ok, for(<<t::binary-50 <- rest>>, do: vertices(t))}

  defp triangles(_), do: {:error, "only binary STLs can be copied"}

  defp vertices(
         <<_n::binary-12, x1::little-float-32, y1::little-float-32, z1::little-float-32,
           x2::little-float-32, y2::little-float-32, z2::little-float-32, x3::little-float-32,
           y3::little-float-32, z3::little-float-32, _attr::binary-2>>
       ),
       do: [[x1, y1, z1], [x2, y2, z2], [x3, y3, z3]]

  # Normals are left zero: readers recompute them from the winding.
  defp place(vs, m) do
    [
      <<0::size(96)>>,
      for(v <- vs, c <- Math.transform_point(m, v), do: <<c::little-float-32>>),
      <<0::16>>
    ]
  end
end
