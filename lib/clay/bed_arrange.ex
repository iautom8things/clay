defmodule Clay.BedArrange do
  @moduledoc """
  CAD-stage bed layout helpers: one-click Auto-Arrange on Bed and Fit-to-Bed
  placement/scaling against the active printer's build volume.

  All calculations are pure and deterministic. Printable parts (`role == "part"`,
  visible, non-laser) are placed flat on `z = 0` and non-overlapping with clean
  spacing, centered on the printer bed `[-W/2, +W/2] x [-D/2, +D/2]`.
  """

  alias Clay.Scene
  alias Clay.Scene.{Math, Object}

  @default_spacing 8.0
  @default_margin 6.0
  @eps 0.05

  @doc """
  Computes flat, non-overlapping bed transforms for every visible printable part
  in `scene` on a printer bed `[bed_w, bed_d, bed_h]`.

  Returns `{:empty, []}` when there are no visible printable parts, or
  `{:ok, %{updates: %{id => attrs}, count: pos_integer(), overflow: non_neg_integer(), placements: [map()]}}`.
  """
  @spec arrange(Scene.t(), map(), [number()], keyword()) ::
          {:empty, []} | {:ok, map()}
  def arrange(%Scene{} = scene, bboxes, [bed_w, bed_d, _bed_h], opts \\ [])
      when is_number(bed_w) and is_number(bed_d) do
    spacing = Keyword.get(opts, :spacing, @default_spacing) * 1.0
    margin = Keyword.get(opts, :margin, @default_margin) * 1.0

    parts = printable_parts(scene)

    if parts == [] do
      {:empty, []}
    else
      usable_w = max(1.0, bed_w - 2.0 * margin)
      usable_d = max(1.0, bed_d - 2.0 * margin)

      items =
        parts
        |> Enum.map(&item_spec(&1, bboxes))
        |> Enum.sort_by(fn item ->
          {-item.rot0.w * item.rot0.d, -max(item.rot0.w, item.rot0.d), item.id}
        end)

      {placed, overflow} = pack_maxrects(items, usable_w, usable_d, spacing)
      centered = center_cluster(placed)

      updates =
        Map.new(centered, fn p ->
          {p.id,
           %{
             "parent" => nil,
             "anchor" => nil,
             "at" => nil,
             "transform" => %{
               "translate" => [p.tx, p.ty, p.tz],
               "rotate" => p.rotate
             }
           }}
        end)

      {:ok,
       %{
         updates: updates,
         count: length(parts),
         overflow: overflow,
         placements: centered
       }}
    end
  end

  @doc """
  Computes an advisory 1-click "Fit to bed" fix for an overhanging part (or all
  overhanging printable parts when `part_id` is nil).

  * If the part's own dimensions fit inside `[bed_w, bed_d, bed_h]`, moves it
    cleanly inside the bed (keeping it flat at `z = 0`).
  * If a primitive or outline part exceeds the bed dimensions, scales it
    uniformly to fit with margin and centers it on the bed.
  * If a SCAD part exceeds the bed dimensions, returns `{:scale_scad, object, factor}`.
  * If a non-resizable mesh exceeds the bed dimensions, centers it and reports
    `:mesh_oversized`.
  """
  @spec fit_to_bed(Scene.t(), map(), map(), [number()], String.t() | nil) ::
          {:noop, String.t()}
          | {:updates, map(), [String.t()], boolean()}
          | {:scale_scad, Object.t(), float()}
          | {:mesh_oversized, Object.t(), map()}
  def fit_to_bed(%Scene{} = scene, bboxes, anchors, [bed_w, bed_d, bed_h], part_id \\ nil) do
    candidates =
      case part_id && Scene.get(scene, part_id) do
        %Object{role: "part", visible: true} = o ->
          if Clay.Laser.part?(o), do: [], else: [o]

        _ ->
          printable_parts(scene)
      end

    overhanging =
      candidates
      |> Enum.map(fn o -> {o, world_box(scene, o, bboxes, anchors)} end)
      |> Enum.filter(fn {_o, box} -> exceeds_bed?(box, bed_w, bed_d, bed_h) end)

    case overhanging do
      [] ->
        {:noop, "Everything already fits on the bed"}

      [{o, box} | _] = list ->
        [sx, sy, sz] = box.size
        oversized? = sx > bed_w + @eps or sy > bed_d + @eps or sz > bed_h + @eps

        if oversized? do
          fit_oversized(o, box, bboxes, bed_w, bed_d, bed_h)
        else
          # Every target fits by dimensions; pull overhanging parts inside the bed.
          updates =
            Map.new(list, fn {part, wb} ->
              {part.id, clamp_into_bed_attrs(scene, part, wb, anchors, bed_w, bed_d, bed_h)}
            end)

          names = Enum.map(list, fn {part, _} -> part.name || part.id end)
          {:updates, updates, names, false}
        end
    end
  end

  @doc "Local bounding box of an object from the manifest map or primitive fallback."
  @spec local_bbox(Object.t(), map()) :: %{min: [float()], max: [float()], size: [float()]}
  def local_bbox(%Object{id: id, source: source}, bboxes) do
    case Map.get(bboxes || %{}, id) do
      %{"min" => [x0, y0, z0], "max" => [x1, y1, z1]}
      when is_number(x0) and is_number(y0) and is_number(z0) and is_number(x1) and is_number(y1) and
             is_number(z1) ->
        %{
          min: [x0 * 1.0, y0 * 1.0, z0 * 1.0],
          max: [x1 * 1.0, y1 * 1.0, z1 * 1.0],
          size: [(x1 - x0) * 1.0, (y1 - y0) * 1.0, (z1 - z0) * 1.0]
        }

      _ ->
        primitive_bbox(source)
    end
  end

  # ---- internals -----------------------------------------------------------

  defp printable_parts(%Scene{objects: objects}) do
    Enum.filter(objects, fn o ->
      o.role == "part" and o.visible != false and not Clay.Laser.part?(o)
    end)
  end

  defp primitive_bbox(%{"type" => "primitive", "shape" => "box", "size" => [w, d, h]})
       when is_number(w) and is_number(d) and is_number(h) do
    %{
      min: [-w / 2.0, -d / 2.0, 0.0],
      max: [w / 2.0, d / 2.0, h * 1.0],
      size: [w * 1.0, d * 1.0, h * 1.0]
    }
  end

  defp primitive_bbox(%{"type" => "primitive", "shape" => "cylinder", "d" => d, "h" => h})
       when is_number(d) and is_number(h) do
    r = d / 2.0
    %{min: [-r, -r, 0.0], max: [r, r, h * 1.0], size: [d * 1.0, d * 1.0, h * 1.0]}
  end

  defp primitive_bbox(%{"type" => "primitive", "shape" => "sphere", "d" => d})
       when is_number(d) do
    r = d / 2.0
    %{min: [-r, -r, -r], max: [r, r, r], size: [d * 1.0, d * 1.0, d * 1.0]}
  end

  defp primitive_bbox(_),
    do: %{min: [-20.0, -20.0, 0.0], max: [20.0, 20.0, 20.0], size: [40.0, 40.0, 20.0]}

  defp print_rotate(%Object{print: %{"rotate" => [rx, ry, rz]}})
       when is_number(rx) and is_number(ry) and is_number(rz),
       do: [rx * 1.0, ry * 1.0, rz * 1.0]

  defp print_rotate(_), do: [0.0, 0.0, 0.0]

  defp item_spec(%Object{} = o, bboxes) do
    box = local_bbox(o, bboxes)
    [rx, ry, rz] = print_rotate(o)
    rot0_angles = [tidy(rx), tidy(ry), tidy(rz)]
    rot90_angles = [tidy(rx), tidy(ry), tidy(wrap_deg(rz + 90.0))]

    %{
      id: o.id,
      name: o.name || o.id,
      rot0: rotated_box(box, rot0_angles),
      rot90: rotated_box(box, rot90_angles)
    }
  end

  defp rotated_box(%{min: [x0, y0, z0], max: [x1, y1, z1]}, angles) do
    m = Math.from_transform(%{"rotate" => angles})

    corners =
      for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1] do
        Math.transform_point(m, [x, y, z])
      end

    {xs, ys, zs} =
      Enum.reduce(corners, {[], [], []}, fn [x, y, z], {ax, ay, az} ->
        {[x | ax], [y | ay], [z | az]}
      end)

    min_x = Enum.min(xs)
    max_x = Enum.max(xs)
    min_y = Enum.min(ys)
    max_y = Enum.max(ys)
    min_z = Enum.min(zs)
    max_z = Enum.max(zs)

    %{
      angles: angles,
      min_x: min_x,
      min_y: min_y,
      min_z: min_z,
      w: max(0.5, max_x - min_x),
      d: max(0.5, max_y - min_y),
      h: max(0.5, max_z - min_z)
    }
  end

  defp world_box(scene, %Object{} = o, bboxes, anchors) do
    %{min: [x0, y0, z0], max: [x1, y1, z1]} = local_bbox(o, bboxes)
    m = Scene.world_matrix(scene, o.id, anchors || %{}, 0)

    corners =
      for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1] do
        Math.transform_point(m, [x, y, z])
      end

    xs = Enum.map(corners, &Enum.at(&1, 0))
    ys = Enum.map(corners, &Enum.at(&1, 1))
    zs = Enum.map(corners, &Enum.at(&1, 2))
    min_x = Enum.min(xs)
    max_x = Enum.max(xs)
    min_y = Enum.min(ys)
    max_y = Enum.max(ys)
    min_z = Enum.min(zs)
    max_z = Enum.max(zs)

    %{
      min: [min_x, min_y, min_z],
      max: [max_x, max_y, max_z],
      size: [max_x - min_x, max_y - min_y, max_z - min_z]
    }
  end

  defp exceeds_bed?(%{min: [x0, y0, _z0], max: [x1, y1, z1], size: [sx, sy, sz]}, bw, bd, bh) do
    hw = bw / 2.0
    hd = bd / 2.0

    x0 < -hw - @eps or x1 > hw + @eps or
      y0 < -hd - @eps or y1 > hd + @eps or
      z1 > bh + @eps or
      sx > bw + @eps or sy > bd + @eps or sz > bh + @eps
  end

  # ---- MaxRects 2D packing (Best Short Side Fit) ---------------------------

  defp pack_maxrects(items, usable_w, usable_d, spacing) do
    # Expand the bin by +spacing on width & depth and inflate each item by +spacing
    # so pairs are guaranteed >= spacing apart without wasting trailing bed margin.
    bin_w = usable_w + spacing
    bin_d = usable_d + spacing
    free0 = [%{x: 0.0, y: 0.0, w: bin_w, d: bin_d}]

    state = %{
      free: free0,
      placed: [],
      overflow: 0,
      overflow_x: 0.0,
      overflow_y: usable_d + spacing,
      overflow_row_d: 0.0
    }

    final =
      Enum.reduce(items, state, fn item, st ->
        case best_placement(st.free, item, spacing) do
          {:ok, x, y, orient} ->
            used = %{x: x, y: y, w: orient.w + spacing, d: orient.d + spacing}
            next_free = st.free |> split_free_rects(used) |> prune_free_rects()

            entry = %{
              id: item.id,
              name: item.name,
              x: x,
              y: y,
              w: orient.w,
              d: orient.d,
              orient: orient
            }

            %{st | free: next_free, placed: [entry | st.placed]}

          :none ->
            orient = item.rot0
            # Start a clean non-overlapping overflow shelf beyond the bed footprint.
            {ox, oy, row_d} =
              if st.overflow_x > 0.0 and st.overflow_x + orient.w > max(usable_w, orient.w) do
                {0.0, st.overflow_y + st.overflow_row_d + spacing, orient.d}
              else
                {st.overflow_x, st.overflow_y, max(st.overflow_row_d, orient.d)}
              end

            entry = %{
              id: item.id,
              name: item.name,
              x: ox,
              y: oy,
              w: orient.w,
              d: orient.d,
              orient: orient
            }

            %{
              st
              | placed: [entry | st.placed],
                overflow: st.overflow + 1,
                overflow_x: ox + orient.w + spacing,
                overflow_y: oy,
                overflow_row_d: row_d
            }
        end
      end)

    {Enum.reverse(final.placed), final.overflow}
  end

  defp best_placement(free_rects, item, spacing) do
    candidates =
      for r <- free_rects,
          {orient, rot_pen} <- [{item.rot0, 0}, {item.rot90, 1}],
          iw = orient.w + spacing,
          id = orient.d + spacing,
          iw <= r.w + 1.0e-6 and id <= r.d + 1.0e-6 do
        rem_x = r.w - iw
        rem_y = r.d - id
        short_side = min(rem_x, rem_y)
        long_side = max(rem_x, rem_y)
        # Prefer upright (0 deg) on ties, best short-side fit, then compact Y/X.
        score =
          {Float.round(short_side, 3), Float.round(long_side, 3), rot_pen, Float.round(r.y, 3),
           Float.round(r.x, 3)}

        {score, r.x, r.y, orient}
      end

    case candidates do
      [] ->
        :none

      list ->
        {_score, x, y, orient} = Enum.min_by(list, &elem(&1, 0))
        {:ok, x, y, orient}
    end
  end

  defp split_free_rects(free_rects, used) do
    Enum.flat_map(free_rects, fn r ->
      if intersects?(r, used) do
        []
        |> maybe_add(r.x, r.y, used.x - r.x, r.d)
        |> maybe_add(used.x + used.w, r.y, r.x + r.w - (used.x + used.w), r.d)
        |> maybe_add(r.x, r.y, r.w, used.y - r.y)
        |> maybe_add(r.x, used.y + used.d, r.w, r.y + r.d - (used.y + used.d))
      else
        [r]
      end
    end)
  end

  defp maybe_add(acc, x, y, w, d) when w > 1.0e-4 and d > 1.0e-4,
    do: [%{x: x, y: y, w: w, d: d} | acc]

  defp maybe_add(acc, _x, _y, _w, _d), do: acc

  defp intersects?(a, b) do
    not (b.x >= a.x + a.w - 1.0e-6 or b.x + b.w <= a.x + 1.0e-6 or
           b.y >= a.y + a.d - 1.0e-6 or b.y + b.d <= a.y + 1.0e-6)
  end

  defp prune_free_rects(rects) do
    Enum.reject(rects, fn a ->
      Enum.any?(rects, fn b -> a != b and contains?(b, a) end)
    end)
  end

  defp contains?(outer, inner) do
    inner.x >= outer.x - 1.0e-6 and inner.y >= outer.y - 1.0e-6 and
      inner.x + inner.w <= outer.x + outer.w + 1.0e-6 and
      inner.y + inner.d <= outer.y + outer.d + 1.0e-6
  end

  defp center_cluster(placed) do
    min_x = placed |> Enum.map(& &1.x) |> Enum.min()
    max_x = placed |> Enum.map(&(&1.x + &1.w)) |> Enum.max()
    min_y = placed |> Enum.map(& &1.y) |> Enum.min()
    max_y = placed |> Enum.map(&(&1.y + &1.d)) |> Enum.max()
    shift_x = -(min_x + max_x) / 2.0
    shift_y = -(min_y + max_y) / 2.0

    Enum.map(placed, fn p ->
      target_x0 = p.x + shift_x
      target_y0 = p.y + shift_y
      tx = tidy(Float.round(target_x0 - p.orient.min_x, 2))
      ty = tidy(Float.round(target_y0 - p.orient.min_y, 2))
      tz = tidy(Float.round(0.0 - p.orient.min_z, 2))

      %{
        id: p.id,
        name: p.name,
        x0: tidy(Float.round(target_x0, 2)),
        x1: tidy(Float.round(target_x0 + p.w, 2)),
        y0: tidy(Float.round(target_y0, 2)),
        y1: tidy(Float.round(target_y0 + p.d, 2)),
        tx: tx,
        ty: ty,
        tz: tz,
        rotate: p.orient.angles
      }
    end)
  end

  # ---- Fit to bed helpers --------------------------------------------------

  defp clamp_into_bed_attrs(
         scene,
         %Object{} = o,
         %{min: [x0, y0, z0], max: [x1, y1, _z1]},
         anchors,
         bw,
         bd,
         _bh
       ) do
    inset = 2.0
    hw = max(0.0, bw / 2.0 - inset)
    hd = max(0.0, bd / 2.0 - inset)

    dx =
      cond do
        x1 - x0 > 2.0 * hw -> -(x0 + x1) / 2.0
        x0 < -hw -> -hw - x0
        x1 > hw -> hw - x1
        true -> 0.0
      end

    dy =
      cond do
        y1 - y0 > 2.0 * hd -> -(y0 + y1) / 2.0
        y0 < -hd -> -hd - y0
        y1 > hd -> hd - y1
        true -> 0.0
      end

    dz = -z0

    world = Scene.world_matrix(scene, o.id, anchors || %{}, 0)
    shifted = Math.multiply(Math.from_transform(%{"translate" => [dx, dy, dz]}), world)
    decomposed = Math.decompose(shifted)

    %{
      "parent" => nil,
      "anchor" => nil,
      "at" => nil,
      "transform" => %{
        "translate" => Enum.map(decomposed["translate"], &tidy(Float.round(&1 * 1.0, 2))),
        "rotate" => Enum.map(decomposed["rotate"], &tidy(Float.round(&1 * 1.0, 2)))
      }
    }
  end

  defp fit_oversized(
         %Object{source: %{"type" => "primitive"} = src} = o,
         %{size: [sx, sy, sz]},
         _bboxes,
         bw,
         bd,
         bh
       ) do
    k = scale_factor(sx, sy, sz, bw, bd, bh)

    {new_source, tz} =
      case src["shape"] do
        "box" ->
          [w, d, h] = src["size"]
          nw = clamp_dim(w * k)
          nd = clamp_dim(d * k)
          nh = clamp_dim(h * k)
          {%{"size" => [nw, nd, nh]}, 0.0}

        "cylinder" ->
          nd = clamp_dim(src["d"] * k)
          nh = clamp_dim(src["h"] * k)
          {%{"d" => nd, "h" => nh}, 0.0}

        "sphere" ->
          nd = clamp_dim(src["d"] * k)
          {%{"d" => nd}, tidy(Float.round(nd / 2.0, 2))}

        _ ->
          {%{}, 0.0}
      end

    attrs = %{
      "parent" => nil,
      "anchor" => nil,
      "at" => nil,
      "source" => new_source,
      "transform" => %{"translate" => [0.0, 0.0, tz], "rotate" => [0.0, 0.0, 0.0]}
    }

    {:updates, %{o.id => attrs}, [o.name || o.id], true}
  end

  defp fit_oversized(
         %Object{source: %{"type" => "scad"}} = o,
         %{size: [sx, sy, sz]},
         _bboxes,
         bw,
         bd,
         bh
       ) do
    {:scale_scad, o, scale_factor(sx, sy, sz, bw, bd, bh)}
  end

  defp fit_oversized(%Object{} = o, _box, bboxes, _bw, _bd, _bh) do
    %{min: [x0, y0, z0], max: [x1, y1, _z1]} = local_bbox(o, bboxes)

    attrs = %{
      "parent" => nil,
      "anchor" => nil,
      "at" => nil,
      "transform" => %{
        "translate" => [
          tidy(Float.round(-(x0 + x1) / 2.0, 2)),
          tidy(Float.round(-(y0 + y1) / 2.0, 2)),
          tidy(Float.round(-z0, 2))
        ],
        "rotate" => [0.0, 0.0, 0.0]
      }
    }

    {:mesh_oversized, o, %{o.id => attrs}}
  end

  defp scale_factor(sx, sy, sz, bw, bd, bh) do
    margin = 4.0
    fx = if sx > 0, do: max(1.0, bw - margin) / sx, else: 1.0
    fy = if sy > 0, do: max(1.0, bd - margin) / sy, else: 1.0
    fz = if sz > 0, do: max(1.0, bh - margin) / sz, else: 1.0
    min(1.0, min(fx, min(fy, fz))) |> max(0.05)
  end

  defp clamp_dim(v), do: tidy(Float.round(max(v * 1.0, 0.5), 1))

  defp wrap_deg(deg) do
    r = :math.fmod(deg + 180.0, 360.0)
    r = if r <= 0.0, do: r + 360.0, else: r
    r - 180.0
  end

  defp tidy(v) when is_float(v) and abs(v) < 1.0e-6, do: 0.0
  defp tidy(v), do: v
end
