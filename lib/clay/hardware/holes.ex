defmodule Clay.Hardware.Holes do
  @moduledoc """
  The holes hardware carves in parts: a feature becomes a few primitives in
  the item's frame (docs/ASSEMBLY.md 2.3), and every copy of every hardware
  object that names a part in its `holes` becomes a `_clay_holes` row of that
  part, `[self, hardware_id, matrix16, shapes]`.

  Primitives:

      ["cyl", d, z0, z1, tear]
      ["cone", d0, d1, z0, z1, tear]
      ["hex", s, z0, z1]
      ["hexslot", s, z0, z1, len]
      ["thread", d, pitch, z0, z1, tear, slop]

  `tear` is nil, or the angle (degrees, in the item's XY plane) of "up" when
  the part is printed: a hole whose axis lies within 60° of horizontal then
  prints as a teardrop pointing that way. A `thread` is a modelled ISO
  internal thread of nominal `d`, which `clay_holes` cuts with BOSL2's
  `threaded_rod(internal = true)` at `$slop = slop`.
  """

  alias Clay.Hardware
  alias Clay.Scene
  alias Clay.Settings
  alias Clay.Scene.{Math, Object}

  @top 50
  @below_tip 50
  @slot 50
  # cos(30°): an axis more than 30° off vertical is within 60° of horizontal.
  @steep 0.866

  @doc """
  The primitives for `feature` of the item in `source` (`{"item", "length",
  "params"}`), with `tolerance` added to every diameter and `tear` as above.
  `slop` is BOSL2's `$slop` for a `thread` (nil: Clay's default fit).
  Unknown items or features give `[]`.
  """
  @spec shapes(map(), String.t(), number(), number() | nil, number() | nil) :: [list()]
  def shapes(%{} = source, feature, tolerance \\ 0, tear \\ nil, slop \\ nil) do
    item = Hardware.item(source["item"])

    case item && item["features"][feature] do
      %{} = f ->
        primitives(
          f,
          resolve(f, Hardware.params(source)),
          length(item, source),
          tolerance || 0,
          tear,
          slop || Settings.default_fit()["slop"]
        )

      _ ->
        []
    end
  end

  defp length(item, source), do: (item["lengths"] && Hardware.length_mm(source)) || 0

  # A feature's numbers may name a param (`{"param": "od", "add": 0.6}`).
  defp resolve(f, params) do
    Map.new(f, fn
      {k, %{"param" => p} = v} -> {k, (params[p] || 0) + (v["add"] || 0)}
      kv -> kv
    end)
  end

  defp primitives(%{"type" => type}, f, len, tol, tear, slop) do
    deep = -len - @below_tip
    d = num(f["d"]) + tol

    case type do
      "through" ->
        [cyl(d, deep, @top, tear)]

      "counterbore" ->
        [cyl(d, deep, 0, tear), cyl(f["head_d"] + tol, 0, @top, tear)]

      "countersink" ->
        head = f["head_d"] + tol
        sink = (head - d) / 2 / :math.tan(f["angle"] / 2 * :math.pi() / 180)

        [
          cyl(d, deep, -sink, tear),
          ["cone", r(d), r(head), r(-sink), 0, tear],
          cyl(head, 0, @top, tear)
        ]

      "blind" ->
        [cyl(d, -len - (f["extra"] || 0), @top, tear)]

      "insert" ->
        [cyl(d, -f["depth"], @top, tear)]

      "pocket" ->
        [cyl(d, -f["depth"], @top, tear)]

      "captive" ->
        [cyl(d, -f["depth"], 0, tear)]

      "bore" ->
        [cyl(d, -len / 2 - f["extra"], len / 2 + f["extra"], tear)]

      "trap" ->
        s = f["s"] + tol
        [["hex", r(s), r(-f["h"]), 0], ["hex", r(s), r(deep), r(-f["h"])]]

      "slot" ->
        [["hexslot", r(f["s"] + tol), r(-f["h"]), 0, @slot]]

      # The thread runs from past the tip to the bearing face; above it a plain
      # bore as wide as the thread's mask lets the screw in.
      "thread" ->
        [
          ["thread", r(d), f["pitch"], r(-len - f["extra"]), 0, tear, slop],
          cyl(d + 4 * slop, 0, @top, tear)
        ]

      _ ->
        []
    end
  end

  defp cyl(d, z0, z1, tear), do: ["cyl", r(d), r(z0), r(z1), tear]

  defp num(nil), do: 0
  defp num(n), do: n

  defp r(x) when is_float(x), do: Float.round(x, 4)
  defp r(x), do: x

  @doc """
  The `_clay_holes` rows of part `part_id`: one per copy of each hardware
  object whose `holes` names it, placing the copy's frame in the part's
  frame at t = 0. Hardware in `drawn` (what the part draws with
  `clay_hardware`) that doesn't name the part gets rows with no shapes, so it
  can still be drawn. Every diameter also grows by the measured fit's `hole`
  for the part's `print.material` on the default printer (`Clay.Settings`),
  and `thread` shapes carry that fit's `slop`. Depends only on the scene, the
  anchors and that fit.
  """
  @spec hole_rows(Scene.t(), Scene.anchors(), String.t(), [String.t()]) :: [list()]
  def hole_rows(scene, anchors, part_id, drawn \\ []),
    do: hole_rows(nil, scene, anchors, part_id, drawn)

  def hole_rows(project, %Scene{} = scene, anchors, part_id, drawn) do
    case Scene.get(scene, part_id) do
      %Object{role: role} = part when role in ["part", "source"] ->
        to_part = scene |> Scene.world_matrix(part_id, anchors, 0.0) |> Math.invert()
        owner = Scene.owner(scene, part)
        up = print_up(owner)
        hole = fit_hole(project, owner)
        slop = fit_slop(project, owner)

        for %Object{role: "hardware"} = hw <- scene.objects,
            feature = (hw.holes || %{})[part_id],
            is_binary(feature) or hw.id in drawn,
            world <- Scene.instance_matrices(scene, hw.id, anchors, 0.0) do
          rel = Math.multiply(to_part, world)

          shapes =
            if feature,
              do: shapes(hw.source, feature, allowance(hw.tolerance, hole), tear(rel, up), slop),
              else: []

          [part_id, hw.id, Enum.map(rel, &r(&1 * 1.0)), shapes]
        end

      _ ->
        []
    end
  end

  # The measured fit's `hole` for the part's material on the default printer
  # (docs/PLUGINS.md 4.11). It is 0 until measured, and then the rows stay
  # exactly as they were.
  defp fit_hole(project, %Object{} = owner),
    do: Settings.fit(project, nil, (Map.get(owner, :print) || %{})["material"])["hole"]

  # BOSL2's $slop for `thread` holes, from the same fit.
  defp fit_slop(project, %Object{} = owner),
    do: Settings.fit(project, nil, (Map.get(owner, :print) || %{})["material"])["slop"]

  defp allowance(tolerance, hole) when hole == 0, do: tolerance || 0
  defp allowance(tolerance, hole), do: (tolerance || 0) + hole

  @doc """
  "Up" when `part` is printed, in the part's own frame: `print.rotate` turns
  the part like OpenSCAD's `rotate`, so up is that rotation's inverse applied
  to +Z. A part without `print.rotate` prints as modelled.
  """
  @spec print_up(Object.t()) :: [float()]
  def print_up(%Object{print: %{"rotate" => [_, _, _] = rot}}) do
    # R^T · [0, 0, 1] is R's third row.
    [_, _, _, _, _, _, _, _, g, h, i | _] =
      Math.from_transform(%{"translate" => [0, 0, 0], "rotate" => rot})

    [g * 1.0, h * 1.0, i * 1.0]
  end

  def print_up(_), do: [0.0, 0.0, 1.0]

  # The tear angle for a copy at `rel` (item frame -> part frame) when the
  # part prints with `up` (part frame) pointing up.
  defp tear(rel, up) do
    [a, b, c, _, d, e, f, _, g, h, i | _] = rel
    [ux, uy, uz] = up
    # R^T · up: up in the item's frame.
    x = a * ux + d * uy + g * uz
    y = b * ux + e * uy + h * uz
    z = c * ux + f * uy + i * uz

    if abs(z) < @steep and x * x + y * y > 1.0e-9,
      do: Float.round(:math.atan2(y, x) * 180 / :math.pi(), 2)
  end
end
