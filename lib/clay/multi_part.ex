defmodule Clay.MultiPart do
  @moduledoc """
  Multi-part CAD operations directly in Clay's workspace:
  - Aligning 2+ objects along world X / Y / Z (min / center / max)
  - Distributing 3+ objects evenly along world X or Y
  - Snapping one object's face flush against another object's face (opposing normals)
  - Direct mesh booleans (Union / Merge and Subtract / Cut) via `clay-py compose`
  """

  alias Clay.{Assembly, Cli, History, Project, Scene}
  alias Clay.Assembly.Stl
  alias Clay.Scene.{Math, Object}

  @movable_roles ~w(part fixture context)
  @boolean_roles ~w(part fixture)
  @compose_timeout to_timeout(minute: 5)
  @axes %{"x" => 0, "y" => 1, "z" => 2}
  @align_modes ~w(min center max)
  @distribute_axes ~w(x y)

  @doc """
  Computes per-object `transform` updates that align `ids` (at least 2 movable
  objects) along `axis` (`"x"`, `"y"`, or `"z"`) to `mode` (`"min"`, `"center"`,
  or `"max"`). Children whose ancestor is also in `ids` move with their ancestor
  and are not translated twice.
  """
  @spec align(Scene.t(), [String.t()], String.t(), String.t(), map(), Scene.anchors()) ::
          {:ok, [{String.t(), map()}]} | {:error, String.t()}
  def align(%Scene{} = scene, ids, axis, mode, bboxes \\ %{}, anchors \\ %{})
      when is_list(ids) do
    with {:ok, axis_idx} <- fetch_axis(axis),
         true <- mode in @align_modes || {:error, "Unknown align mode #{inspect(mode)}."},
         {:ok, items} <- resolve_movable_roots(scene, ids, bboxes, anchors, 2) do
      group_min = items |> Enum.map(&Enum.at(&1.min, axis_idx)) |> Enum.min()
      group_max = items |> Enum.map(&Enum.at(&1.max, axis_idx)) |> Enum.max()
      group_center = (group_min + group_max) / 2.0

      updates =
        for item <- items,
            delta = align_delta(item, axis_idx, mode, group_min, group_center, group_max),
            abs(delta) > 1.0e-5 do
          shift = put_axis([0.0, 0.0, 0.0], axis_idx, delta)
          {item.object.id, world_translate_change(scene, item.object.id, shift, anchors)}
        end

      {:ok, updates}
    end
  end

  @doc """
  Computes per-object `transform` updates that evenly distribute `ids` (at least
  3 movable objects) along world `"x"` or `"y"`. Outer objects stay fixed; inner
  objects get equal clear gaps when they fit without overlapping, or equal center
  spacing when they overlap.
  """
  @spec distribute(Scene.t(), [String.t()], String.t(), map(), Scene.anchors()) ::
          {:ok, [{String.t(), map()}]} | {:error, String.t()}
  def distribute(%Scene{} = scene, ids, axis, bboxes \\ %{}, anchors \\ %{})
      when is_list(ids) do
    with true <-
           axis in @distribute_axes ||
             {:error, "Distribute supports X or Y, not #{inspect(axis)}."},
         {:ok, axis_idx} <- fetch_axis(axis),
         {:ok, items} <- resolve_movable_roots(scene, ids, bboxes, anchors, 3) do
      sorted =
        Enum.sort_by(items, fn item ->
          c = (Enum.at(item.min, axis_idx) + Enum.at(item.max, axis_idx)) / 2.0
          {c, item.object.id}
        end)

      first = hd(sorted)
      last = List.last(sorted)
      inner = sorted |> Enum.drop(1) |> Enum.drop(-1)
      n = length(sorted)

      first_max = Enum.at(first.max, axis_idx)
      last_min = Enum.at(last.min, axis_idx)
      available = last_min - first_max

      inner_sum =
        Enum.reduce(inner, 0.0, fn item, acc ->
          acc + (Enum.at(item.max, axis_idx) - Enum.at(item.min, axis_idx))
        end)

      deltas =
        if available >= inner_sum - 1.0e-6 do
          gap = (available - inner_sum) / (n - 1)

          {list, _cursor} =
            Enum.map_reduce(inner, first_max + gap, fn item, cursor ->
              min_i = Enum.at(item.min, axis_idx)
              size_i = Enum.at(item.max, axis_idx) - min_i
              {{item, cursor - min_i}, cursor + size_i + gap}
            end)

          list
        else
          first_c = (Enum.at(first.min, axis_idx) + Enum.at(first.max, axis_idx)) / 2.0
          last_c = (Enum.at(last.min, axis_idx) + Enum.at(last.max, axis_idx)) / 2.0
          step = (last_c - first_c) / (n - 1)

          inner
          |> Enum.with_index(1)
          |> Enum.map(fn {item, idx} ->
            c_i = (Enum.at(item.min, axis_idx) + Enum.at(item.max, axis_idx)) / 2.0
            {item, first_c + idx * step - c_i}
          end)
        end

      updates =
        for {item, delta} <- deltas, abs(delta) > 1.0e-5 do
          shift = put_axis([0.0, 0.0, 0.0], axis_idx, delta)
          {item.object.id, world_translate_change(scene, item.object.id, shift, anchors)}
        end

      {:ok, updates}
    end
  end

  @doc """
  Computes the `transform` update that rotates and translates `source_id` so its
  world face `(source_point, source_normal)` seats flush against `target_id`'s
  world face `(target_point, target_normal)` with opposing normals (`n1' = -n2`).
  """
  @spec snap_face(Scene.t(), String.t(), map(), String.t(), map(), Scene.anchors()) ::
          {:ok, {String.t(), map()}} | {:error, String.t()}
  def snap_face(%Scene{} = scene, source_id, source_hit, target_id, target_hit, anchors \\ %{}) do
    with true <- source_id != target_id || {:error, "Pick faces on two different parts."},
         %Object{} = src <-
           Scene.get(scene, source_id) || {:error, "Unknown part #{inspect(source_id)}."},
         %Object{} = _dst <-
           Scene.get(scene, target_id) || {:error, "Unknown part #{inspect(target_id)}."},
         true <- src.role in @movable_roles || {:error, "#{src.name} can't be moved."},
         {:ok, p1, n1} <- parse_face_hit(source_hit),
         {:ok, p2, n2} <- parse_face_hit(target_hit) do
      delta = snap_delta_matrix(p1, n1, p2, n2)
      world_before = Scene.world_matrix(scene, src.id, anchors, 0)
      world_after = Math.multiply(delta, world_before)
      local = Scene.local_from_world(scene, src.id, world_after, anchors) |> round_transform()
      {:ok, {src.id, %{"transform" => local}}}
    end
  end

  @doc """
  The rigid world-space 4x4 delta matrix mapping `(p1, n1)` onto `(p2, -n2)`.
  """
  @spec snap_delta_matrix([number()], [number()], [number()], [number()]) :: Math.matrix()
  def snap_delta_matrix(p1, n1, p2, n2) do
    n1 = vec_norm(n1)
    target_n = n2 |> vec_norm() |> vec_neg()
    r = rotation_between(n1, target_n)
    rp1 = mat3_mul_vec(r, p1)
    [tx, ty, tz] = vec_sub(p2, rp1)
    [[r00, r01, r02], [r10, r11, r12], [r20, r21, r22]] = r

    [
      r00,
      r01,
      r02,
      tx,
      r10,
      r11,
      r12,
      ty,
      r20,
      r21,
      r22,
      tz,
      0.0,
      0.0,
      0.0,
      1.0
    ]
  end

  @doc """
  Runs a direct boolean (`"union"` or `"subtract"`) on two scene parts using
  `clay-py compose`, writes the resulting mesh to `.clay/objects/`, replaces the
  two input parts in `.clay/scene.json` with the clean resulting part, and
  records a History checkpoint before changing the scene so Cmd-Z restores both
  original parts.
  """
  @spec boolean(Project.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok,
           %{
             object: Object.t(),
             undo: integer() | nil,
             base_name: String.t(),
             tool_name: String.t()
           }}
          | {:error, String.t()}
  def boolean(%Project{} = project, op, base_id, tool_id, opts \\ [])
      when op in ~w(union subtract) do
    scene = Scene.load(project)

    with true <- base_id != tool_id || {:error, "Select two different parts."},
         %Object{} = base <-
           Scene.get(scene, base_id) || {:error, "Unknown part #{inspect(base_id)}."},
         %Object{} = tool <-
           Scene.get(scene, tool_id) || {:error, "Unknown part #{inspect(tool_id)}."},
         true <-
           (base.role in @boolean_roles and tool.role in @boolean_roles) ||
             {:error, "Booleans work on solid parts and fixtures."},
         true <-
           (not Clay.Laser.part?(base) and not Clay.Laser.part?(tool)) ||
             {:error, "Laser sheet parts can't be combined with 3D booleans."},
         {:ok, base_stl, tool_stl} <- ensure_stls(project, base.id, tool.id) do
      anchors = Scene.cached_anchors(project)
      world_base = Scene.world_matrix(scene, base.id, anchors, 0)
      world_tool = Scene.world_matrix(scene, tool.id, anchors, 0)
      rel_matrix = Math.multiply(Math.invert(world_base), world_tool) |> round_matrix()

      new_id = result_id(scene, base, op)
      suffix = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
      rel_file = ".clay/objects/#{new_id}_#{suffix}.stl"
      dest_stl = Path.join(project.dir, rel_file)
      tmp_stl = "#{dest_stl}.#{System.unique_integer([:positive])}.tmp.stl"
      spec_path = Project.path(project, "out/gen/#{new_id}_#{suffix}.boolean.json")

      File.mkdir_p!(Path.dirname(dest_stl))
      File.mkdir_p!(Path.dirname(spec_path))

      entry = %{"id" => tool.id, "stl" => tool_stl, "matrix" => rel_matrix}

      spec = %{
        "body" => base_stl,
        "add" => if(op == "union", do: [entry], else: []),
        "carve" => if(op == "subtract", do: [entry], else: []),
        "protect" => [],
        "holes" => nil,
        "out" => tmp_stl
      }

      File.write!(spec_path, Jason.encode_to_iodata!(spec))

      try do
        with {:ok, _done} <-
               Cli.py(["compose", "--spec", spec_path],
                 timeout: @compose_timeout,
                 error_event: true
               ),
             %{} = _stats <-
               Stl.stats(tmp_stl) ||
                 {:error, "The resulting mesh came out empty or unreadable."},
             :ok <- File.rename(tmp_stl, dest_stl) do
          label =
            if op == "union",
              do: "Before merging #{base.name} and #{tool.name}",
              else: "Before cutting #{base.name} with #{tool.name}"

          undo =
            case History.checkpoint(project, label, "user") do
              {:ok, %{"n" => n}} ->
                n

              :unchanged ->
                with [%{"n" => n} | _] <- History.list(project), do: n, else: (_ -> nil)

              _ ->
                nil
            end

          new_attrs = %{
            "id" => new_id,
            "name" => result_name(base, tool, op),
            "role" => "part",
            "color" => base.color,
            "visible" => true,
            "parent" => if(base.parent == tool.id, do: nil, else: base.parent),
            "anchor" => if(base.parent == tool.id, do: nil, else: base.anchor),
            "at" => nil,
            "source" => %{"type" => "mesh", "file" => rel_file},
            "transform" =>
              if(base.parent == tool.id,
                do: world_base |> Math.decompose() |> round_transform(),
                else: base.transform
              )
          }

          case replace_with_boolean_part(project, base.id, tool.id, new_attrs, anchors) do
            {:ok, obj} ->
              if Keyword.get(opts, :render, true),
                do: Assembly.render(project, views: false)

              {:ok, %{object: obj, undo: undo, base_name: base.name, tool_name: tool.name}}

            {:error, msg} ->
              File.rm(dest_stl)
              {:error, msg}
          end
        else
          {:error, error} ->
            File.rm(tmp_stl)
            {:error, boolean_failure(op, base.name, tool.name, error)}
        end
      after
        File.rm(spec_path)
      end
    end
  end

  defp ensure_stls(project, base_id, tool_id) do
    base_stl = Project.path(project, "out/objects/#{base_id}.stl")
    tool_stl = Project.path(project, "out/objects/#{tool_id}.stl")

    if File.regular?(base_stl) and File.regular?(tool_stl) do
      {:ok, base_stl, tool_stl}
    else
      case Assembly.render(project, views: false, broadcast: false) do
        {:ok, _} ->
          if File.regular?(base_stl) and File.regular?(tool_stl),
            do: {:ok, base_stl, tool_stl},
            else: {:error, "Render both parts first before running a boolean."}

        {:error, _} ->
          {:error, "Render both parts cleanly before running a boolean."}
      end
    end
  end

  defp replace_with_boolean_part(project, base_id, tool_id, new_attrs, anchors) do
    Scene.locked(project, fn ->
      with {:ok, scene} <- Scene.read(project),
           {:ok, after_base, _} <- Scene.without_object(scene, base_id, anchors),
           {:ok, after_tool, _} <- Scene.without_object(after_base, tool_id, anchors) do
        obj = Object.from_map(new_attrs)
        next = %{after_tool | objects: after_tool.objects ++ [obj]}

        case Scene.save(project, next) do
          :ok -> {:ok, obj}
          {:error, msg} -> {:error, msg}
        end
      end
    end)
  end

  defp result_id(scene, %Object{id: base_id}, op) do
    suffix = if op == "union", do: "merged", else: "cut"
    taken = MapSet.new(scene.objects, & &1.id)
    base = String.slice("#{base_id}_#{suffix}", 0, 40)

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}_#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp result_name(%Object{name: a}, %Object{name: b}, "union"), do: "#{a} + #{b}"
  defp result_name(%Object{name: a}, _b, "subtract"), do: "#{a} (cut)"

  defp boolean_failure("subtract", base, tool, %{"code" => "empty"}),
    do: "Cutting #{base} with #{tool} removes the entire part."

  defp boolean_failure(op, base, _tool, %{"code" => "not_closed", "open_edges" => n}) do
    verb = if op == "union", do: "merge", else: "cut"
    "Clay can't #{verb} #{base}: the mesh isn't closed (#{n} open edges)."
  end

  defp boolean_failure(op, base, _tool, %{"code" => "inverted"}) do
    verb = if op == "union", do: "merge", else: "cut"
    "Clay can't #{verb} #{base}: the mesh is inside out."
  end

  defp boolean_failure(op, base, _tool, %{"code" => "self_intersecting"}) do
    verb = if op == "union", do: "merge", else: "cut"
    "Clay can't #{verb} #{base} cleanly: its surface crosses itself."
  end

  defp boolean_failure(_op, _base, _tool, %{"message" => message}), do: message
  defp boolean_failure(_op, _base, _tool, message) when is_binary(message), do: message
  defp boolean_failure(_op, _base, _tool, other), do: inspect(other)

  ## Bounding boxes & transforms

  @doc "World-space axis-aligned bounding box `{min, max}` for an object, or `nil`."
  @spec world_bbox(Scene.t(), Object.t(), map(), Scene.anchors()) ::
          %{min: [float()], max: [float()]} | nil
  def world_bbox(%Scene{} = scene, %Object{} = obj, bboxes \\ %{}, anchors \\ %{}) do
    with %{min: [x0, y0, z0], max: [x1, y1, z1]} <- local_bbox(obj, bboxes[obj.id]) do
      m = Scene.world_matrix(scene, obj.id, anchors, 0)

      corners =
        for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1] do
          Math.transform_point(m, [x, y, z])
        end

      xs = Enum.map(corners, &Enum.at(&1, 0))
      ys = Enum.map(corners, &Enum.at(&1, 1))
      zs = Enum.map(corners, &Enum.at(&1, 2))

      %{
        min: [Enum.min(xs), Enum.min(ys), Enum.min(zs)],
        max: [Enum.max(xs), Enum.max(ys), Enum.max(zs)]
      }
    end
  end

  defp local_bbox(_obj, %{"min" => [x0, y0, z0], "max" => [x1, y1, z1]})
       when is_number(x0) and is_number(y0) and is_number(z0) and is_number(x1) and
              is_number(y1) and is_number(z1) do
    %{min: [x0 * 1.0, y0 * 1.0, z0 * 1.0], max: [x1 * 1.0, y1 * 1.0, z1 * 1.0]}
  end

  defp local_bbox(
         %Object{source: %{"type" => "primitive", "shape" => "box", "size" => [x, y, z]}},
         _
       )
       when is_number(x) and is_number(y) and is_number(z) do
    %{min: [-x / 2.0, -y / 2.0, 0.0], max: [x / 2.0, y / 2.0, z * 1.0]}
  end

  defp local_bbox(
         %Object{source: %{"type" => "primitive", "shape" => "cylinder", "d" => d, "h" => h}},
         _
       )
       when is_number(d) and is_number(h) do
    r = d / 2.0
    %{min: [-r, -r, 0.0], max: [r, r, h * 1.0]}
  end

  defp local_bbox(%Object{source: %{"type" => "primitive", "shape" => "sphere", "d" => d}}, _)
       when is_number(d) do
    r = d / 2.0
    %{min: [-r, -r, -r], max: [r, r, r]}
  end

  defp local_bbox(_, _), do: nil

  defp resolve_movable_roots(scene, ids, bboxes, anchors, min_count) do
    unique_ids = ids |> Enum.uniq() |> Enum.filter(&is_binary/1)
    id_set = MapSet.new(unique_ids)

    roots =
      for id <- unique_ids,
          %Object{} = obj <- [Scene.get(scene, id)],
          obj.role in @movable_roles,
          not ancestor_selected?(scene, obj, id_set) do
        {obj, world_bbox(scene, obj, bboxes, anchors)}
      end

    cond do
      length(roots) < min_count ->
        {:error, "Select at least #{min_count} parts first."}

      Enum.any?(roots, fn {_obj, box} -> is_nil(box) end) ->
        {:error, "Render the selected parts before aligning them."}

      true ->
        items =
          Enum.map(roots, fn {obj, %{min: min, max: max}} ->
            %{object: obj, min: min, max: max}
          end)

        {:ok, items}
    end
  end

  defp ancestor_selected?(scene, %Object{parent: parent}, id_set) when is_binary(parent) do
    ancestor_selected?(scene, parent, id_set, MapSet.new())
  end

  defp ancestor_selected?(_scene, _obj, _id_set), do: false

  defp ancestor_selected?(scene, id, id_set, seen) do
    cond do
      MapSet.member?(id_set, id) ->
        true

      MapSet.member?(seen, id) ->
        false

      true ->
        case Scene.get(scene, id) do
          %Object{parent: parent} when is_binary(parent) ->
            ancestor_selected?(scene, parent, id_set, MapSet.put(seen, id))

          _ ->
            false
        end
    end
  end

  defp align_delta(item, axis_idx, "min", group_min, _group_center, _group_max),
    do: group_min - Enum.at(item.min, axis_idx)

  defp align_delta(item, axis_idx, "max", _group_min, _group_center, group_max),
    do: group_max - Enum.at(item.max, axis_idx)

  defp align_delta(item, axis_idx, "center", _group_min, group_center, _group_max) do
    c = (Enum.at(item.min, axis_idx) + Enum.at(item.max, axis_idx)) / 2.0
    group_center - c
  end

  defp world_translate_change(scene, id, shift, anchors) do
    world_before = Scene.world_matrix(scene, id, anchors, 0)
    world_after = Math.multiply(Math.from_transform(%{"translate" => shift}), world_before)
    local = Scene.local_from_world(scene, id, world_after, anchors) |> round_transform()
    %{"transform" => local}
  end

  defp fetch_axis(axis) do
    case Map.fetch(@axes, axis) do
      {:ok, idx} -> {:ok, idx}
      :error -> {:error, "Unknown axis #{inspect(axis)}."}
    end
  end

  defp put_axis(vec, idx, value), do: List.replace_at(vec, idx, value)

  defp parse_face_hit(%{"point" => [px, py, pz], "normal" => [nx, ny, nz]})
       when is_number(px) and is_number(py) and is_number(pz) and is_number(nx) and
              is_number(ny) and is_number(nz) do
    len = :math.sqrt(nx * nx + ny * ny + nz * nz)

    if len > 1.0e-6 do
      {:ok, [px * 1.0, py * 1.0, pz * 1.0], [nx / len, ny / len, nz / len]}
    else
      {:error, "Invalid face normal."}
    end
  end

  defp parse_face_hit(_), do: {:error, "Invalid face selection."}

  ## 3D vector & rotation math

  defp rotation_between(from, to) do
    c = vec_dot(from, to)

    cond do
      c > 1.0 - 1.0e-6 ->
        [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]

      c < -1.0 + 1.0e-6 ->
        # 180-degree rotation around an orthogonal cardinal-aligned axis.
        ref =
          [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
          |> Enum.min_by(&abs(vec_dot(from, &1)))

        [ux, uy, uz] = vec_cross(from, ref) |> vec_norm()

        [
          [2 * ux * ux - 1.0, 2 * ux * uy, 2 * ux * uz],
          [2 * uy * ux, 2 * uy * uy - 1.0, 2 * uy * uz],
          [2 * uz * ux, 2 * uz * uy, 2 * uz * uz - 1.0]
        ]

      true ->
        [vx, vy, vz] = vec_cross(from, to)
        k = 1.0 / (1.0 + c)

        # R = I + [v]_x + k * [v]_x^2
        [
          [1.0 - k * (vy * vy + vz * vz), -vz + k * vx * vy, vy + k * vx * vz],
          [vz + k * vx * vy, 1.0 - k * (vx * vx + vz * vz), -vx + k * vy * vz],
          [-vy + k * vx * vz, vx + k * vy * vz, 1.0 - k * (vx * vx + vy * vy)]
        ]
    end
  end

  defp mat3_mul_vec([[a, b, c], [d, e, f], [g, h, i]], [x, y, z]),
    do: [a * x + b * y + c * z, d * x + e * y + f * z, g * x + h * y + i * z]

  defp vec_dot([a, b, c], [x, y, z]), do: a * x + b * y + c * z
  defp vec_sub([a, b, c], [x, y, z]), do: [a - x, b - y, c - z]
  defp vec_neg([a, b, c]), do: [-a, -b, -c]
  defp vec_cross([a, b, c], [x, y, z]), do: [b * z - c * y, c * x - a * z, a * y - b * x]

  defp vec_norm([a, b, c]) do
    l = :math.sqrt(a * a + b * b + c * c)
    if l > 1.0e-9, do: [a / l, b / l, c / l], else: [0.0, 0.0, 1.0]
  end

  defp round_transform(local) do
    Map.new(local, fn {k, v} ->
      {k, Enum.map(v, &tidy(Float.round(&1 * 1.0, 2)))}
    end)
  end

  defp round_matrix(m), do: Enum.map(m, &(Float.round(&1 * 1.0, 6) + 0.0))

  defp tidy(v) when is_float(v) do
    v = if abs(v) < 1.0e-9, do: 0.0, else: v
    if v == trunc(v), do: trunc(v), else: v
  end

  defp tidy(v), do: v
end
