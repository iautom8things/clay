defmodule Clay.Guide.Pictures do
  @moduledoc """
  The guide's pictures (docs/ASSEMBLY.md 5.3): one `clay-py look` view per
  step, 1600 x 1200, with the step's objects 60 % of the way in, the step
  before at rest, older steps ghosted, red arrows along each move and the
  step's hardware highlighted; and step 0, an exploded overview with step
  numbers. Pictures are cached by their look spec under `.clay/out/guide/`.
  """

  require Logger

  alias Clay.{Assembly, Cli, Guide, Project, Scene}
  alias Clay.Guide.Arrow
  alias Clay.Scene.Math

  @size [1600, 1200]
  @pose 0.6
  @ghost 0.25
  @around 0.45
  @context 0.3
  @highlight "#2563eb"
  @arrow "#dc2626"
  @max_arrows 8
  @timeout to_timeout(minute: 5)

  @doc """
  Renders (or reuses) every picture of `guide`: `{:ok, [{n, png}]}`, step 0
  being the overview.
  """
  @spec render(Project.t(), map(), Scene.t()) ::
          {:ok, [{non_neg_integer(), Path.t()}]} | {:error, String.t()}
  def render(%Project{} = project, guide, %Scene{} = _scene) do
    with %{"objects" => rows} <- Assembly.manifest(project) || {:error, "nothing is rendered yet"} do
      dir = Project.path(project, "out/guide")

      rows =
        rows
        |> Enum.map(&put_stl(&1, project))
        |> Enum.filter(& &1["stl"])
        |> Map.new(&{&1["id"], &1})

      jobs =
        [{0, overview(guide, rows, dir)}] ++
          for {_s, n} <- Enum.with_index(guide["steps"], 1), do: {n, step(guide, n, rows, dir)}

      results =
        jobs
        |> Task.async_stream(fn {n, spec} -> {n, look(spec, dir)} end,
          max_concurrency: 4,
          timeout: @timeout,
          on_timeout: :kill_task
        )
        |> Enum.zip_with(jobs, fn
          {:ok, result}, _ -> result
          {:exit, reason}, {n, _} -> {n, {:error, "stopped: #{inspect(reason)}"}}
        end)

      case for({n, {:error, msg}} <- results, do: "step #{n}: #{msg}") do
        [] ->
          pics = for {n, {:ok, png}} <- results, do: {n, png}
          prune(dir, Enum.map(pics, &elem(&1, 1)))
          {:ok, pics}

        errors ->
          {:error, "Couldn't draw the guide's pictures: " <> Enum.join(errors, "; ")}
      end
    end
  end

  @doc "Copies the pictures to `dir` as `step_<nn>.png`, removing older ones. Returns the paths."
  @spec publish([{non_neg_integer(), Path.t()}], Path.t()) :: [Path.t()]
  def publish(pics, dir) do
    File.mkdir_p!(dir)
    out = for {n, png} <- pics, do: {png, Path.join(dir, "step_#{pad(n)}.png")}
    keep = MapSet.new(out, &elem(&1, 1))

    for old <- Path.wildcard(Path.join(dir, "step_*.png")), old not in keep, do: File.rm(old)
    for {from, to} <- out, do: File.cp!(from, to)
    Enum.map(out, &elem(&1, 1))
  end

  def pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp put_stl(row, project) do
    stl = Assembly.stl_path(project, row["id"])
    if File.regular?(stl), do: Map.put(row, "stl", stl), else: row
  end

  ## One step

  defp step(guide, n, rows, dir) do
    payload = Guide.viewer_payload(guide, n)
    step = Enum.at(guide["steps"], n - 1)
    lit = MapSet.new(payload["highlight"])

    context =
      for id <- step["targets"] || [],
          r = rows[id],
          r["role"] == "context",
          r["visible"] != false,
          do: draw(r, base(r), @context)

    seats =
      for m <- payload["current"],
          step["kind"] != "prepare",
          m["with"] == nil,
          r = rows[m["id"]],
          do: box_centre(r, base(r))

    cam = step["camera"] || auto_camera(payload, rows)
    eye = view_dir(cam["azimuth"], cam["elevation"])

    # a check draws its moving object itself: half way, with a faint rest pose
    moving_id = (payload["motion"] || %{})["id"]

    rest =
      for id <- payload["shown"], id != moving_id, r = rows[id] do
        around? = Enum.any?(seats, &(inside?(&1, r) or blocks?(r, &1, eye)))
        draw(r, base(r), if(around?, do: @around, else: 1.0))
      end

    ghost =
      for id <- payload["ghost"], id != moving_id, r = rows[id], do: draw(r, base(r), @ghost)

    {moving, starts, arrows} =
      case payload["motion"] do
        %{"id" => id} -> check_motion(id, rows, dir)
        _ -> moves(payload["current"], rows, lit, dir)
      end

    # A part going into another is framed with what it goes into, so the picture
    # shows where it ends up (a hinge pin framed alone came out as a close-up of
    # the pin and its arrow, the box cut off), however many steps ago that went
    # in (a tray sliding into a frame placed two steps back). Screws stay close up.
    into =
      for id <- payload["shown"] ++ payload["ghost"],
          r = rows[id],
          Enum.any?(payload["current"], &(rows[&1["id"]]["role"] == "part")),
          Enum.any?(seats, &inside?(&1, r)),
          do: id

    focus =
      for(id <- payload["focus"], rows[id] && rows[id]["role"] != "context", do: id) ++
        into ++ Enum.map(starts, & &1["id"]) ++ Enum.map(arrows, & &1["id"])

    # A check frames everything: the moving piece with what it moves on.
    focus = if focus == [] or payload["motion"], do: nil, else: Enum.uniq(focus)

    %{
      "objects" => List.flatten([context, ghost, rest, moving, starts, arrows]),
      "views" => [view(step, cam, focus)],
      "size" => @size,
      "legend" => false,
      "markers" => []
    }
  end

  # The step's objects 60 % of the way in and an arrow behind each copy pointing
  # the way it moves; an object without an arrow gets an invisible copy at its
  # start to frame by.
  defp moves(current, rows, lit, dir) do
    by_id = Map.new(current, &{&1["id"], &1})

    current
    |> Enum.filter(&Map.has_key?(rows, &1["id"]))
    |> Enum.map(fn m ->
      r = rows[m["id"]]
      at = riding(r, m, @pose, by_id, rows)
      start = riding(r, m, 0.0, by_id, rows)
      colour = if MapSet.member?(lit, m["id"]), do: @highlight, else: nil
      drawn = draw(r, at, 1.0, colour)
      ghost = r |> draw(start, 0.0) |> List.first() |> Map.put("id", m["id"] <> "__start")
      u = own_move?(m) && travel(r, m)
      arrows = if u, do: arrows(r, at, u, m, dir), else: []
      # the arrow already shows where it comes from; framing the far start too left
      # a roof that starts 200 mm up small in an empty picture
      {drawn, if(arrows == [], do: [ghost], else: []), arrows}
    end)
    |> unzip3()
  end

  defp own_move?(m), do: m["direction"] != nil or m["path"] != nil

  # A fastener or a prepared insert rides on the part it comes with (`with`),
  # on top of its own move.
  @doc false
  def riding(r, m, p, by_id, rows) do
    own = pose(r, m, p)

    with w when is_binary(w) <- m["with"],
         %{} = wm <- by_id[w],
         %{} = wr <- rows[w] do
      Math.multiply(Math.multiply(pose(wr, wm, p), Math.invert(base(wr))), own)
    else
      _ -> own
    end
  end

  # A check step: the moving object half way along its motion, its rest pose
  # ghosted, an arrow the way it goes.
  defp check_motion(id, rows, dir) do
    case rows[id] do
      %{"frames" => [_, _ | _]} = r ->
        half = frame_at(r, 0.5)
        out = sub(box_centre(r, frame_at(r, 1.0)), box_centre(r, base(r)))
        len = norm(out)

        arrows =
          if len > 1 do
            u = scale(out, 1 / len)
            arrows(r, half, u, %{"distance_mm" => len}, dir, :ahead)
          else
            []
          end

        {[draw(r, half, 1.0)],
         [draw(r, base(r), 0.3) |> List.first() |> Map.put("id", id <> "__rest")], arrows}

      _ ->
        {[], [], []}
    end
  end

  defp unzip3(list) do
    {Enum.flat_map(list, &elem(&1, 0)), Enum.flat_map(list, &elem(&1, 1)),
     Enum.flat_map(list, &elem(&1, 2))}
  end

  # Where object `r` is at progress `p` (0 at its start, 1 seated) of move `m`.
  defp pose(r, m, p) do
    case m do
      %{"path" => %{"from_t" => t}} when is_number(t) ->
        if r["frames"], do: frame_at(r, t * (1 - p)), else: base(r)

      %{"direction" => [_, _, _] = d} ->
        Math.multiply(Math.from_transform(%{"translate" => away(d, m, p)}), base(r))

      _ ->
        base(r)
    end
  end

  # How far from its seat a move leaves the object at progress `p`: back along
  # `then` first (the last leg), then along `direction`.
  defp away(d, m, p) do
    l1 = (m["distance_mm"] || 0) * 1.0

    {d2, l2} =
      case m["then"] do
        %{"direction" => [_, _, _] = d2, "distance_mm" => l2} -> {unit(d2), l2 * 1.0}
        _ -> {[0.0, 0.0, 0.0], 0.0}
      end

    left = (l1 + l2) * (1 - p)
    leg1 = max(left - l2, 0.0)
    leg2 = min(left, l2)
    scale(add(scale(unit(d), leg1), scale(d2, leg2)), -1.0)
  end

  # The unit direction the object moves at the picture's pose, toward its seat.
  defp travel(r, m) do
    d = sub(origin(pose(r, m, 1.0)), origin(pose(r, m, @pose - 0.05)))
    if norm(d) < 1.0e-6, do: nil, else: unit(d)
  end

  # Arrows behind each copy (at most a few), pointing at it along `u`; with
  # `:ahead`, in front of it, pointing on.
  defp arrows(r, at, u, m, dir, where \\ :behind) do
    total = (m["distance_mm"] || 0) * 1.0
    total = if total <= 0, do: path_length(r, m), else: total
    want = total |> Kernel.*(0.5) |> max(12.0) |> min(60.0)
    {stl, len} = Arrow.stl(dir, want)

    for {copy, i} <- Enum.with_index(copies(r, at)), i < @max_arrows do
      c = box_centre(r, copy)

      half =
        r
        |> faces_of(copy)
        |> Enum.map(fn {axis, size} -> abs(dot(axis, u)) * size / 2 end)
        |> Enum.sum()

      gap = 3 + Arrow.radius(len)

      tail =
        case where do
          :behind -> sub(c, scale(u, half + gap + len))
          :ahead -> add(c, scale(u, half + gap))
        end

      %{
        "id" => "arrow_#{r["id"]}_#{i}",
        "label" => "Move",
        "stl" => stl,
        "matrix" => Arrow.matrix(tail, u),
        "color" => @arrow,
        "alpha" => 1.0
      }
    end
  end

  # The object's own box axes in the world, with its size along each.
  defp faces_of(%{"bbox" => %{"min" => lo, "max" => hi}}, m) do
    cols = for i <- 0..2, do: unit([Enum.at(m, i), Enum.at(m, 4 + i), Enum.at(m, 8 + i)])
    Enum.zip(cols, sub(hi, lo))
  end

  defp faces_of(_r, _m), do: []

  defp path_length(r, %{"path" => %{"from_t" => t}}) when is_number(t),
    do: norm(sub(origin(frame_at(r, t)), origin(base(r))))

  defp path_length(_r, _m), do: 30.0

  ## The overview

  # Every assembled object pulled back 65 % along its own move, on top of the
  # pull of what it goes onto, with each step's number on its objects.
  defp overview(guide, rows, _dir) do
    steps = guide["steps"]
    moves = for s <- steps, m <- s["moves"] || [], into: %{}, do: {m["object"], {s, m}}

    rider_of =
      for s <- steps, s["kind"] == "prepare", id <- s["objects"], into: %{}, do: {id, s["part"]}

    targets =
      for s <- steps, id <- s["objects"], into: %{}, do: {id, List.first(s["targets"] || [])}

    ids =
      for s <- steps,
          s["kind"] != "check",
          id <- s["objects"],
          Map.has_key?(rows, id),
          uniq: true,
          do: id

    ids =
      Enum.uniq(
        ids ++
          for(s <- steps, s["kind"] == "prepare", p = s["part"], Map.has_key?(rows, p), do: p)
      )

    offsets = Enum.reduce(ids, %{}, &offset(&1, moves, targets, rider_of, rows, &2, 0))

    drawn =
      for id <- ids do
        r = rows[id]

        m =
          Math.multiply(
            Math.from_transform(%{"translate" => Map.get(offsets, id, [0, 0, 0])}),
            base(r)
          )

        {id, m}
      end

    objects = Enum.flat_map(drawn, fn {id, m} -> draw(rows[id], m, 1.0) end)
    at = Map.new(drawn)

    markers =
      for s <- steps,
          s["kind"] != "check",
          id = Enum.find(s["objects"], &Map.has_key?(at, &1)),
          do: %{
            "at" => box_centre(rows[id], at[id]),
            "label" => to_string(s["n"]),
            "color" => "#111827"
          }

    %{
      "objects" => objects,
      "views" => [
        %{
          "title" => "All the parts",
          "azimuth" => -60,
          "elevation" => 25,
          "fit" => Enum.filter(ids, &(rows[&1]["role"] != "context"))
        }
      ],
      "size" => @size,
      "legend" => false,
      "markers" => markers
    }
  end

  defp offset(id, moves, targets, rider_of, rows, acc, depth) do
    if Map.has_key?(acc, id) or depth > 32 do
      acc
    else
      own =
        case {moves[id], rows[id]} do
          {{_s, m}, %{} = r} -> exploded(r, m)
          _ -> [0, 0, 0]
        end

      parent = rider_of[id] || targets[id]

      acc =
        if parent && parent != id,
          do: offset(parent, moves, targets, rider_of, rows, acc, depth + 1),
          else: acc

      Map.put(acc, id, add(own, Map.get(acc, parent, [0, 0, 0])))
    end
  end

  # The object's whole move, stretched to at least 40 % of its size so small
  # moves still read as apart.
  defp exploded(r, m) do
    d = sub(origin(pose(r, m, 0.0)), origin(base(r)))

    size =
      case r["bbox"] do
        %{"size" => s} -> norm(s)
        _ -> 0
      end

    len = norm(d)
    if len < 1.0e-6, do: d, else: scale(d, max(len, 0.4 * size) / len)
  end

  ## Views

  defp view(step, cam, focus) do
    %{
      "title" => "Step #{step["n"]}",
      "azimuth" => cam["azimuth"],
      "elevation" => cam["elevation"],
      "zoom" => cam["zoom"] || 1.0,
      "fit" => focus
    }
  end

  @doc """
  The automatic camera for a step. It looks across the step's main move
  (at least 30° off it) and as square as it can onto the faces of what moves,
  so a roof panel coming down at an angle isn't seen edge on, with a lean
  toward the usual front-right view. Azimuths every 15°, elevations 20° to
  50°, or -20° to -50° when the move goes up into its seat. A check step
  looks across the way the moving object's middle travels. The viewer's guide
  mode does the same (guide.js).
  """
  def auto_camera(payload, rows) do
    {u, ids} =
      case payload["current"] do
        [m | _] = cur ->
          {m["direction"] || motion_dir(rows[m["id"]]), Enum.map(cur, & &1["id"])}

        _ ->
          {motion_dir(rows[(payload["motion"] || %{})["id"]]), [(payload["motion"] || %{})["id"]]}
      end

    faces = for id <- ids, r = rows[id], r["bbox"], do: faces(r)
    {az, el} = best_view(u && unit(u), List.flatten(faces))
    %{"azimuth" => az, "elevation" => el, "zoom" => 1.0}
  end

  # Each box face of an object as {world normal, area}, in its own frame's axes.
  defp faces(%{"bbox" => %{"min" => lo, "max" => hi}} = r) do
    [sx, sy, sz] = sub(hi, lo)
    m = base(r)
    cols = for i <- 0..2, do: unit([Enum.at(m, i), Enum.at(m, 4 + i), Enum.at(m, 8 + i)])
    Enum.zip(cols, [sy * sz, sx * sz, sx * sy])
  end

  defp faces(_), do: []

  @doc false
  def best_view(u, faces) do
    for az <- -180..165//15, el <- elevations(u) do
      d = view_dir(az, el)
      across = if u, do: :math.sqrt(max(0.0, 1 - :math.pow(dot(d, u), 2))), else: 1.0
      area = faces |> Enum.map(fn {n, a} -> abs(dot(d, n)) * a end) |> Enum.sum()
      area = if faces == [], do: 1.0, else: area
      lean = (1 + 0.3 * :math.cos((az + 60) * :math.pi() / 180)) * (1 - 0.004 * abs(abs(el) - 30))
      score = if across < 0.5, do: 0.0, else: area * across * lean
      {score, {az, el}}
    end
    |> Enum.max_by(&elem(&1, 0))
    |> elem(1)
  end

  # A piece pushed up into its seat (a magnet into a lid's underside) is seen from below.
  defp elevations([_, _, z]) when z > 0.7, do: [-20, -30, -40, -50]
  defp elevations(_u), do: [20, 30, 40, 50]

  defp view_dir(az, el) do
    {a, e} = {az * :math.pi() / 180, el * :math.pi() / 180}
    [:math.cos(e) * :math.cos(a), :math.cos(e) * :math.sin(a), :math.sin(e)]
  end

  defp motion_dir(%{"frames" => [_, _ | _]} = r),
    do: sub(box_centre(r, frame_at(r, 1.0)), box_centre(r, base(r)))

  defp motion_dir(_), do: nil

  ## Drawing

  defp draw(r, m, alpha, colour \\ nil) do
    for {copy, i} <- Enum.with_index(copies(r, m)) do
      %{
        "id" => if(i == 0, do: r["id"], else: "#{r["id"]}__#{i}"),
        "label" => r["name"] || r["id"],
        "stl" => r["stl"],
        "matrix" => copy,
        "color" => colour || r["color"],
        "alpha" => alpha
      }
    end
  end

  # Hardware copies: each instance is relative to the row's matrix (2.6).
  defp copies(%{"instances" => [_ | _] = rel}, m), do: Enum.map(rel, &Math.multiply(m, &1))
  defp copies(_r, m), do: [m]

  defp base(%{"matrix" => [_ | _] = m}), do: m
  defp base(_), do: Math.identity()

  defp frame_at(%{"frames" => frames} = r, t) when is_list(frames) and length(frames) > 1 do
    times = r["times"] || Enum.map(0..(length(frames) - 1), &(&1 / (length(frames) - 1)))
    pairs = Enum.zip(times, frames)

    case Enum.find_index(times, &(&1 >= t)) do
      nil ->
        List.last(frames)

      0 ->
        hd(frames)

      i ->
        {t0, f0} = Enum.at(pairs, i - 1)
        {t1, f1} = Enum.at(pairs, i)
        k = if t1 > t0, do: (t - t0) / (t1 - t0), else: 0
        Enum.zip_with(f0, f1, &(&1 + (&2 - &1) * k))
    end
  end

  defp frame_at(r, _t), do: base(r)

  # True when point `c` is inside object `r`'s box at rest: it is around the
  # step's objects (a frame around the spring glued into it), so it is drawn
  # see-through.
  defp inside?(c, r) do
    {lo, hi} = world_box(r["bbox"], base(r))
    Enum.all?(Enum.zip([lo, c, hi]), fn {l, x, h} -> x > l and x < h end)
  end

  # True when object `r`'s box at rest stands between point `c` and the camera,
  # looking back along `eye`: the roof put on last step hides the tray sliding in
  # under it, so it is drawn see-through like a frame around the seat.
  defp blocks?(r, c, eye) do
    {lo, hi} = world_box(r["bbox"], base(r))

    {t0, t1} =
      Enum.zip([lo, hi, c, eye])
      |> Enum.reduce({0.0, 1.0e9}, fn {l, h, x, d}, {t0, t1} ->
        if abs(d) < 1.0e-9 do
          if x > l and x < h, do: {t0, t1}, else: {1.0, 0.0}
        else
          {a, b} = {(l - x) / d, (h - x) / d}
          {max(t0, min(a, b)), min(t1, max(a, b))}
        end
      end)

    t0 < t1
  end

  defp box_centre(r, m) do
    {lo, hi} = world_box(r["bbox"], m)
    scale(add(lo, hi), 0.5)
  end

  defp world_box(%{"min" => [x0, y0, z0], "max" => [x1, y1, z1]}, m) do
    points =
      for x <- [x0, x1], y <- [y0, y1], z <- [z0, z1], do: Math.transform_point(m, [x, y, z])

    cols = Enum.zip_with(points, & &1)
    {Enum.map(cols, &Enum.min/1), Enum.map(cols, &Enum.max/1)}
  end

  defp world_box(_, m), do: {origin(m), origin(m)}

  defp origin(m), do: Math.transform_point(m, [0, 0, 0])

  ## look

  defp look(spec, dir) do
    key =
      :crypto.hash(:sha256, [Jason.encode!(spec), Enum.map(spec["objects"], &stamp(&1["stl"]))])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    png = Path.join([dir, "pics", key <> ".png"])

    if File.regular?(png) do
      {:ok, png}
    else
      File.mkdir_p!(Path.dirname(png))
      tmp = "#{Path.rootname(png)}.#{System.unique_integer([:positive])}"
      File.write!(tmp <> ".json", Jason.encode!(spec))

      result =
        Cli.py(["look", "--spec", tmp <> ".json", "--out", tmp <> ".png"], timeout: @timeout)

      File.rm(tmp <> ".json")

      case result do
        {:ok, _} ->
          File.rename!(tmp <> ".png", png)
          {:ok, png}

        {:error, msg} ->
          File.rm(tmp <> ".png")
          Logger.warning("guide picture failed: #{msg}")
          {:error, msg}
      end
    end
  end

  defp stamp(path) do
    case File.stat(path) do
      {:ok, %{mtime: mtime, size: size}} -> :erlang.term_to_binary({mtime, size})
      _ -> ""
    end
  end

  defp prune(dir, keep) do
    keep = MapSet.new(keep)
    for old <- Path.wildcard(Path.join([dir, "pics", "*.png"])), old not in keep, do: File.rm(old)
  end

  ## Vectors

  defp add(a, b), do: Enum.zip_with(a, b, &+/2)
  defp sub(a, b), do: Enum.zip_with(a, b, &-/2)
  defp scale(a, k), do: Enum.map(a, &(&1 * k))
  defp norm(a), do: :math.sqrt(Enum.sum(Enum.map(a, &(&1 * &1))))
  defp unit(a), do: scale(a, 1 / max(norm(a), 1.0e-9))
  defp dot(a, b), do: a |> Enum.zip_with(b, &*/2) |> Enum.sum()
end
