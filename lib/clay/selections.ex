defmodule Clay.Selections do
  @moduledoc """
  Surfaces the user picked in the viewer's Select surface mode
  (docs/PLUGINS.md 4.13), saved for a plugin's region to name:

      .clay/selections/<id>.json
      {"id": "sel_1696341234", "object": "knob", "stl_sha256": "...", "triangles": [0, 1, 5], "at": "..."}

  Triangle indices are facets of the object's rendered STL
  (`Clay.Assembly.stl_path/2`), whose hash is kept: a plugin run refuses a
  selection made on an older render.
  """

  alias Clay.{Assembly, Project, Scene}

  @type t :: %{String.t() => term()}

  @doc "Where selection `id` lives."
  @spec path(Project.t(), String.t()) :: Path.t()
  def path(%Project{} = project, id), do: Project.path(project, "selections/#{id}.json")

  @doc """
  Saves the faces `triangles` of object `id` as a new selection. The indices
  must be facets of its current render.

  With `base: true` they are facets of what a rerun of the plugin that made
  `id` starts from: its source's render (`id_src`), so the Texture panel's
  painting on a textured part names the untextured faces. An object no plugin
  made is its own base.
  """
  @spec save(Project.t(), String.t(), [non_neg_integer()], keyword()) ::
          {:ok, t()} | {:error, String.t()}
  def save(project, id, triangles, opts \\ [])

  def save(%Project{} = project, id, triangles, opts) when is_binary(id) and is_list(triangles) do
    with {:ok, object} <- object(project, id),
         stl = Assembly.stl_path(project, if(opts[:base], do: base(object), else: id)),
         {:ok, body} <- read(stl, id),
         {:ok, faces} <- faces(triangles, facets(body), id) do
      sel =
        %{
          "id" => new_id(project),
          "object" => id,
          "stl_sha256" => :crypto.hash(:sha256, body) |> Base.encode16(case: :lower),
          "triangles" => faces,
          "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
        }
        |> put_strokes(opts[:strokes])

      file = path(project, sel["id"])
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, Jason.encode!(sel))
      {:ok, sel}
    end
  end

  def save(_project, _id, _triangles, _opts),
    do: {:error, "a selection needs an object and its faces"}

  @doc "The object whose render a rerun of `object` starts from: its source, or itself."
  @spec base(Clay.Scene.Object.t()) :: String.t()
  def base(%{derived: %{"from" => from}}) when is_binary(from), do: from
  def base(%{id: id}), do: id

  defp put_strokes(sel, [_ | _] = strokes) do
    if Enum.all?(strokes, &stroke?/1), do: Map.put(sel, "strokes", strokes), else: sel
  end

  defp put_strokes(sel, _), do: sel

  defp stroke?(%{"add" => add} = s) when is_boolean(add) do
    case Map.delete(s, "add") do
      %{"all" => true} = rest when map_size(rest) == 1 ->
        true

      %{"faces" => f} = rest when map_size(rest) == 1 ->
        is_list(f) and Enum.all?(f, &is_integer/1)

      %{"dabs" => d} = rest when map_size(rest) == 1 ->
        is_list(d) and Enum.all?(d, &dab?/1)

      _ ->
        false
    end
  end

  defp stroke?(_), do: false

  defp dab?(d), do: is_list(d) and length(d) == 7 and Enum.all?(d, &is_number/1)

  @doc "What the agent reads: `selected surface: sel_1696341234 (1,204 faces on knob)`."
  @spec note(t()) :: String.t()
  def note(%{"id" => id, "object" => object, "triangles" => faces}),
    do: "selected surface: #{id} (#{count(length(faces))} faces on #{object})"

  defp object(project, id) do
    case Scene.read(project) do
      {:ok, scene} ->
        case Scene.get(scene, id) do
          nil -> {:error, "there is no object #{id}"}
          o -> {:ok, o}
        end

      error ->
        error
    end
  end

  defp read(stl, id) do
    case File.read(stl) do
      {:ok, body} -> {:ok, body}
      _ -> {:error, "#{id} hasn't rendered, so its surface can't be selected"}
    end
  end

  # Facets in a binary STL (its header says how many) or an ASCII one.
  defp facets(<<_::binary-size(80), n::little-32, rest::binary>>) when byte_size(rest) == n * 50,
    do: n

  defp facets(body), do: length(:binary.matches(body, "facet normal"))

  defp faces(triangles, n, id) do
    faces = triangles |> Enum.uniq() |> Enum.sort()

    cond do
      faces == [] -> {:error, "no faces selected"}
      Enum.all?(faces, &(is_integer(&1) and &1 >= 0 and &1 < n)) -> {:ok, faces}
      true -> {:error, "the selection doesn't fit #{id}'s current render: select it again"}
    end
  end

  defp new_id(project) do
    base = "sel_#{System.os_time(:second)}"

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}_#{&1}"))
    |> Enum.find(&(not File.exists?(path(project, &1))))
  end

  defp count(n) when n < 1000, do: Integer.to_string(n)

  defp count(n),
    do:
      "#{count(div(n, 1000))},#{n |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")}"
end
