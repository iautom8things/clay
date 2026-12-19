defmodule Clay.Eval.Mesh do
  @moduledoc """
  Whether an STL is one closed body, counted as `clay-py printability` counts
  (docs/SCENES.md): faces that share a vertex are one piece; a piece with no
  volume (thinner than 0.01 mm on average, as a boolean's leftover sheet) prints
  nothing and isn't a body; and a mesh is closed when every edge has an even
  number of faces, since parts cut with a swept negative keep a few pinch edges.
  """

  @sliver_mm 0.01

  @type topology :: %{
          bodies: non_neg_integer(),
          slivers: non_neg_integer(),
          closed: boolean(),
          triangles: non_neg_integer()
        }

  @spec topology(Path.t()) :: {:ok, topology()} | {:error, String.t()}
  def topology(path) do
    with {:ok, data} <- File.read(path),
         [_ | _] = triangles <- triangles(data) do
      {:ok, measure(triangles)}
    else
      {:error, reason} ->
        {:error, "can't read #{Path.basename(path)}: #{:file.format_error(reason)}"}

      _ ->
        {:error, "#{Path.basename(path)} has no triangles"}
    end
  end

  # [{[key, key, key], [point, point, point]}]: a key names a vertex exactly as
  # the file writes it, so shared corners weld without a tolerance.
  defp triangles(<<_header::binary-80, count::little-32, rest::binary>> = data) do
    if byte_size(rest) == count * 50, do: binary(rest, []), else: ascii(data)
  end

  defp triangles(data), do: ascii(data)

  defp binary(
         <<_normal::binary-12, a::binary-12, b::binary-12, c::binary-12, _::binary-2,
           rest::binary>>,
         acc
       ) do
    case Enum.map([a, b, c], &point/1) do
      [[_, _, _] = p, [_, _, _] = q, [_, _, _] = r] ->
        binary(rest, [{[a, b, c], [p, q, r]} | acc])

      _ ->
        binary(rest, acc)
    end
  end

  defp binary(_done, acc), do: acc

  # A NaN or infinite coordinate doesn't match a float segment.
  defp point(<<x::little-float-32, y::little-float-32, z::little-float-32>>), do: [x, y, z]
  defp point(_), do: nil

  defp ascii("solid" <> _ = data) do
    ~r/vertex\s+(\S+)\s+(\S+)\s+(\S+)/
    |> Regex.scan(data, capture: :all_but_first)
    |> Enum.chunk_every(3, 3, :discard)
    |> Enum.map(fn corners ->
      {Enum.map(corners, &Enum.join(&1, " ")),
       Enum.map(corners, fn xyz -> Enum.map(xyz, &number/1) end)}
    end)
  end

  defp ascii(_), do: []

  defp number(text) do
    case Float.parse(text) do
      {n, _} -> n
      :error -> 0.0
    end
  end

  defp measure(triangles) do
    {index, faces} =
      Enum.reduce(triangles, {%{}, []}, fn {keys, points}, {index, faces} ->
        {index, ids} =
          Enum.reduce(keys, {index, []}, fn key, {index, ids} ->
            case index do
              %{^key => id} -> {index, [id | ids]}
              _ -> {Map.put(index, key, map_size(index)), [map_size(index) | ids]}
            end
          end)

        case Enum.reverse(ids) do
          [a, b, c] when a != b and b != c and a != c -> {index, [{{a, b, c}, points} | faces]}
          _degenerate -> {index, faces}
        end
      end)

    closed =
      faces
      |> Enum.flat_map(fn {{a, b, c}, _} -> [edge(a, b), edge(b, c), edge(c, a)] end)
      |> Enum.frequencies()
      |> Enum.all?(fn {_edge, n} -> rem(n, 2) == 0 end)

    pieces = pieces(map_size(index), faces)
    bodies = Enum.count(pieces, &body?/1)

    %{bodies: bodies, slivers: length(pieces) - bodies, closed: closed, triangles: length(faces)}
  end

  defp edge(a, b) when a < b, do: {a, b}
  defp edge(a, b), do: {b, a}

  # Faces grouped by the connected piece of the vertex graph they belong to.
  defp pieces(vertex_count, faces) do
    graph = :digraph.new()

    try do
      for v <- 0..(vertex_count - 1)//1, do: :digraph.add_vertex(graph, v)

      for {{a, b, c}, _points} <- faces do
        :digraph.add_edge(graph, a, b)
        :digraph.add_edge(graph, b, c)
      end

      piece =
        for {vertices, i} <- Enum.with_index(:digraph_utils.components(graph)),
            v <- vertices,
            into: %{},
            do: {v, i}

      faces |> Enum.group_by(fn {{a, _, _}, _} -> piece[a] end) |> Map.values()
    after
      :digraph.delete(graph)
    end
  end

  # Twice the volume over the area is the average thickness of a closed piece.
  defp body?(faces) do
    {volume, area} =
      Enum.reduce(faces, {0.0, 0.0}, fn {_, [p, q, r]}, {v, a} ->
        {v + dot(p, cross(q, r)) / 6, a + norm(cross(sub(q, p), sub(r, p))) / 2}
      end)

    area > 0 and abs(2 * volume / area) >= @sliver_mm
  end

  defp sub([a, b, c], [x, y, z]), do: [a - x, b - y, c - z]
  defp cross([a, b, c], [x, y, z]), do: [b * z - c * y, c * x - a * z, a * y - b * x]
  defp dot([a, b, c], [x, y, z]), do: a * x + b * y + c * z
  defp norm(v), do: :math.sqrt(dot(v, v))
end
