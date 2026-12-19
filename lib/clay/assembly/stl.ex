defmodule Clay.Assembly.Stl do
  @moduledoc "Bounding box, volume and triangle count of an STL file, binary or ASCII."

  @empty {[1.0e30, 1.0e30, 1.0e30], [-1.0e30, -1.0e30, -1.0e30], 0.0, 0}

  @doc "Publishes local viewer identities without adding links to hosted checkpoints."
  def publish(path, meta) do
    if Clay.Hosted.enabled?(), do: Map.delete(meta, "h"), else: publish_local(path, meta)
  end

  defp publish_local(path, meta) do
    bytes = File.read!(path)
    h = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    unless meta["h"] == h and File.regular?(path <> ".gz") do
      tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

      try do
        File.write!(tmp, :zlib.gzip(bytes))
        File.rename!(tmp, path <> ".gz")
      after
        File.rm(tmp)
      end
    end

    # The mutable render path remains the cache/adoption input. Viewers use a
    # content-addressed inode so a reload during settlement sees the same bytes.
    for suffix <- ["", ".gz"], not String.ends_with?(path, ".body.stl") do
      destination = asset(path, h) <> suffix

      unless File.regular?(destination) do
        case File.ln(path <> suffix, destination) do
          :ok -> :ok
          {:error, :eexist} -> :ok
          {:error, reason} -> raise File.Error, reason: reason, action: "link", path: destination
        end
      end
    end

    Map.put(meta, "h", h)
  end

  def asset(path, h), do: Path.rootname(path) <> ".#{h}.stl"

  @doc """
  `%{bbox: %{min:, max:, size:}, volume_mm3:, triangles:}`, or `nil` when the
  file is missing, empty or not an STL. The volume is exact for closed meshes
  and meaningless for open ones. The box keeps the STL's own precision, since
  explode and framing compute with it; round it where it's shown.
  """
  def stats(path) do
    with {:ok, data} <- File.read(path),
         {lo, hi, vol, n} when n > 0 <- fold(data) do
      %{
        bbox: %{min: round6(lo), max: round6(hi), size: round6(Enum.zip_with(hi, lo, &-/2))},
        volume_mm3: Float.round(vol, 1),
        triangles: n
      }
    else
      _ -> nil
    end
  end

  defp fold(<<_header::binary-80, count::little-32, rest::binary>> = data) do
    if byte_size(rest) == count * 50, do: binary(rest, @empty), else: ascii(data)
  end

  defp fold(data), do: ascii(data)

  defp binary(
         <<_n::binary-12, x1::little-float-32, y1::little-float-32, z1::little-float-32,
           x2::little-float-32, y2::little-float-32, z2::little-float-32, x3::little-float-32,
           y3::little-float-32, z3::little-float-32, _attr::binary-2, rest::binary>>,
         acc
       ),
       do: binary(rest, add(acc, [x1, y1, z1], [x2, y2, z2], [x3, y3, z3]))

  # A NaN or infinite coordinate doesn't match a float segment; skip that triangle.
  defp binary(<<_skip::binary-50, rest::binary>>, acc), do: binary(rest, acc)
  defp binary(_done, acc), do: acc

  defp ascii("solid" <> _ = data) do
    Regex.scan(~r/vertex\s+(\S+)\s+(\S+)\s+(\S+)/, data, capture: :all_but_first)
    |> Enum.map(fn xyz -> Enum.map(xyz, &(&1 |> Float.parse() |> elem(0))) end)
    |> Enum.chunk_every(3, 3, :discard)
    |> Enum.reduce(@empty, fn [a, b, c], acc -> add(acc, a, b, c) end)
  rescue
    _ -> :error
  end

  defp ascii(_), do: :error

  defp add({lo, hi, vol, n}, a, b, c),
    do:
      {lo |> vmin(a) |> vmin(b) |> vmin(c), hi |> vmax(a) |> vmax(b) |> vmax(c),
       vol + signed(a, b, c), n + 1}

  defp vmin([x, y, z], [p, q, r]), do: [min(x, p), min(y, q), min(z, r)]
  defp vmax([x, y, z], [p, q, r]), do: [max(x, p), max(y, q), max(z, r)]

  # a · (b × c) / 6: summed over a closed mesh, its volume.
  defp signed([ax, ay, az], [bx, by, bz], [cx, cy, cz]),
    do: (ax * (by * cz - bz * cy) - ay * (bx * cz - bz * cx) + az * (bx * cy - by * cx)) / 6.0

  defp round6(v), do: Enum.map(v, &Float.round(&1 * 1.0, 6))
end
