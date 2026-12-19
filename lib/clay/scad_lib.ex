defmodule Clay.ScadLib do
  @moduledoc """
  Writes `.clay/clay.scad`, the library that part sources `include`. The
  contract is in docs/SCENES.md under "Generated library".

  Seven lookup tables tell the modules where things are and how loose to make
  fits. A render passes each
  part only its own rows as `-D` overrides (see `defines/1`), so a part's
  output depends on exactly the rows its cache key covers. The file on disk
  holds every row, with absolute paths, so it also works from the OpenSCAD
  desktop app. There `clay_self` is `""`, and an id that only one part uses
  still resolves.

  Tables, rows as lists:

    * `negatives`: `[self, fixture_id, matrix16, stl]`. The STL is the swept,
      grown fixture in the fixture's seated frame; the matrix places it in
      self's frame. Moving the fixture or its anchor only changes the matrix.
    * `fixtures`: `[self, fixture_id, matrix16, stl]`, the fixture at t = 0.
    * `objects`: `[id, stl]`, every rendered object in its own frame.
    * `boxes`: `[self, id, [min, max], clearance]`, the box around `id` at t = 0
      in self's frame, which `clay_box` returns, and `id`'s clearance (0 unless
      it's a fixture; a fixture at the default follows the measured slip fit of
      self's material), which `clay_clearance` returns.
    * `holes`: `[self, hardware_id, matrix16, shapes]`, one row per copy of a
      hardware object: the copy's frame in self's frame at t = 0 and the
      primitives its hole feature cuts there (`Clay.Hardware.Holes`, contract
      in docs/ASSEMBLY.md 2.3). `clay_holes` cuts them; `clay_hardware` draws
      the hardware's STL (from `objects`) at each copy. A `thread` shape is cut
      with BOSL2, so the file includes BOSL2 while the scene has a `thread`
      hole (`ensure/1` sees to that before any part renders).
    * `fit`: `[self, [press, slip, free, hole, slop]]`, the measured fit for
      self's material (docs/PLUGINS.md 4.11), which `clay_fit` returns. Only
      parts that call `clay_fit` get a row; without one it returns the
      defaults.
    * `laser`: `[self, [thickness, press, slip, free]]`, the user's sheet of a
      laser part's material (docs/LASER.md 2), which `clay_sheet` and
      `clay_slot` read. Only laser parts that call them get a row.

  A laser part draws on layers: `clay_cut()`, `clay_engrave()` and
  `clay_score()` show their children only while `clay_layer` (passed with
  `-D`) names their layer, or always at its default `"all"`.
  """

  alias Clay.{Hardware, Project, Scene, Settings}
  alias Clay.Scene.Object

  @fit_keys ~w(press slip free hole slop)

  @modules """
  // The object being rendered. Clay passes -D clay_self="<object id>".
  clay_self = "";

  // Publishes a named frame on this object. Objects pinned to it follow it.
  // Call it at the top level, outside any translate/rotate: OpenSCAD can't tell a
  // module where it sits, so put the offset in `at` and `rot`.
  module clay_anchor(name, at = [0, 0, 0], rot = [0, 0, 0])
    echo(clay_anchor = [name, at, is_num(rot) ? [0, 0, rot] : rot]);

  // Fixture `id` grown by its clearance and swept along its motion, in this part's frame.
  module clay_negative(id) {
    echo(clay_uses = ["negative", id]);
    row = _clay_row(_clay_negatives, id);
    if (is_undef(row)) echo(clay_missing_negative = id);
    else multmatrix(row[2]) import(row[3], convexity = 10);
  }

  // Fixture `id` where it sits in this part's frame at t = 0. `%clay_fixture("id");` ghosts it.
  module clay_fixture(id) {
    echo(clay_uses = ["fixture", id]);
    row = _clay_row(_clay_fixtures, id);
    if (is_undef(row)) echo(clay_missing_fixture = id);
    else multmatrix(row[2]) import(row[3], convexity = 10);
  }

  // Any object's rendered STL, in that object's own frame.
  module clay_object(id) {
    echo(clay_uses = ["object", id]);
    hits = [for (row = _clay_objects) if (row[0] == id) row[1]];
    if (len(hits) == 0) echo(clay_missing_object = id);
    else import(hits[0], convexity = 10);
  }

  // The user's measured clearance, mm per side, for this part's material on the
  // default printer: "press", "slip", "free", "hole" or "slop". Unmeasured, Clay's
  // defaults. After BOSL2's include: $slop = clay_fit("slop");
  function clay_fit(kind) =
    echo(clay_uses = ["fit", "*"])
    let (i = [for (k = [0 : 4]) if (_clay_fit_keys[k] == kind) k],
         rows = [for (row = _clay_fit) if (row[0] == clay_self || clay_self == "") row[1]])
    len(i) == 0 ? echo(clay_missing_fit = kind) undef
    : len(rows) > 0 ? rows[0][i[0]] : _clay_fit_default[i[0]];

  // Laser parts (docs/LASER.md). Clay renders each layer on its own with
  // -D clay_layer="cut", "engrave" or "score"; "all" (the OpenSCAD app) shows them all.
  clay_layer = "all";

  // The material that stays. Every outline and hole of it is a closed path the laser
  // cuts through. Draw the part at its true size: Clay offsets the cut for the kerf.
  module clay_cut() {
    echo(clay_laser_layer = "cut");
    if (clay_layer == "cut") children();
    else if (clay_layer == "all") color("#d9b98c") children();
  }

  // Filled regions burned into the top face, all at one setting: no greys or shading.
  module clay_engrave() {
    echo(clay_laser_layer = "engrave");
    if (clay_layer == "engrave") children();
    else if (clay_layer == "all") color("#5b3a1e") children();
  }

  // Regions whose closed outline the laser traces lightly: fold lines, details.
  module clay_score() {
    echo(clay_laser_layer = "score");
    if (clay_layer == "score") children();
    else if (clay_layer == "all") color("#2563eb") children();
  }

  // This laser part's sheet thickness: what the user measured, else the material's nominal.
  function clay_sheet() = echo(clay_uses = ["laser", "*"]) _clay_laser_row()[0];

  // The width of a slot that takes this sheet: its thickness plus the measured fit,
  // "press" (stays put), "slip" (slides in by hand) or "free" (loose).
  function clay_slot(kind = "press") =
    echo(clay_uses = ["laser", "*"])
    let (i = [for (k = [0 : 2]) if (_clay_slot_keys[k] == kind) k], row = _clay_laser_row())
    len(i) == 0 ? echo(clay_missing_slot = kind) undef : row[0] + row[1 + i[0]];

  function _clay_laser_row() =
    let (rows = [for (row = _clay_laser) if (row[0] == clay_self || clay_self == "") row[1]])
    len(rows) > 0 ? rows[0] : _clay_laser_default;

  _clay_slot_keys = ["press", "slip", "free"];
  _clay_laser_default = [3, 0, 0.1, 0.25];

  _clay_fit_keys = #{inspect(@fit_keys)};
  _clay_fit_default = #{inspect(Enum.map(@fit_keys, &Clay.Settings.default_fit()[&1]))};

  // [[minx, miny, minz], [maxx, maxy, maxz]] around object `id` where it sits in this
  // part's frame at t = 0, or undef before it has rendered. Size a part from what it holds.
  function clay_box(id) =
    echo(clay_uses = ["box", id])
    let (row = _clay_row(_clay_boxes, id))
    is_undef(row) ? echo(clay_missing_box = id) undef : row[2];

  // The gap fixture `id`'s negative leaves around it (0 for other objects), or undef
  // before it has rendered. Its pocket's floor is at clay_box(id)[0][2] - clay_clearance(id).
  function clay_clearance(id) =
    echo(clay_uses = ["box", id])
    let (row = _clay_row(_clay_boxes, id))
    is_undef(row) || len(row) < 4 ? echo(clay_missing_box = id) undef : row[3];

  // Every hole that hardware passing through this part needs, in this part's frame.
  // `id` limits it to one hardware object. Subtract it once, after the body:
  //   difference() { body(); clay_holes(); }
  module clay_holes(id = undef) {
    key = is_undef(id) ? "*" : id;
    echo(clay_uses = ["holes", key]);
    rows = _clay_hole_rows(id);
    if (len(rows) == 0) echo(clay_missing_holes = key);
    for (row = rows) multmatrix(row[2]) for (s = row[3]) _clay_hole(s);
  }

  // Hardware object `id` (every copy) where it sits in this part's frame at t = 0.
  // `%clay_hardware("roof_l_screws");` ghosts it while you model.
  module clay_hardware(id) {
    echo(clay_uses = ["hardware", id]);
    stl = [for (row = _clay_objects) if (row[0] == id) row[1]];
    rows = _clay_hole_rows(id);
    if (len(stl) == 0 || len(rows) == 0) echo(clay_missing_hardware = id);
    else for (row = rows) multmatrix(row[2]) import(stl[0], convexity = 10);
  }

  // This part's hole rows (for `id`, or all). Outside Clay, the rows of one part only.
  function _clay_hole_rows(id) =
    let (hits = [for (row = _clay_holes) if ((is_undef(id) || row[1] == id) && (row[0] == clay_self || clay_self == "")) row],
         selves = [for (row = hits) if (row[0] != hits[0][0]) row])
    clay_self != "" || len(selves) == 0 ? hits : [];

  // One primitive: ["cyl", d, z0, z1, tear], ["cone", d0, d1, z0, z1, tear],
  // ["hex", s, z0, z1], ["hexslot", s, z0, z1, len] or ["thread", d, pitch, z0, z1, tear, slop].
  // A tear angle makes a round hole a teardrop pointing that way, so it prints lying
  // down without sagging.
  module _clay_hole(s) {
    if (s[0] == "cyl") translate([0, 0, s[2]]) _clay_round(s[1], s[1], s[3] - s[2], s[4]);
    else if (s[0] == "cone") translate([0, 0, s[3]]) _clay_round(s[1], s[2], s[4] - s[3], s[5]);
    else if (s[0] == "hex") translate([0, 0, s[2]]) _clay_hex(s[1], s[3] - s[2]);
    else if (s[0] == "hexslot") translate([0, 0, s[2]]) hull() {
      _clay_hex(s[1], s[3] - s[2]);
      translate([s[4], 0, 0]) _clay_hex(s[1], s[3] - s[2]);
    }
    else if (s[0] == "thread") translate([0, 0, s[3]]) _clay_thread(s[1], s[2], s[4] - s[3], s[5], s[6]);
  }

  // An ISO internal thread of nominal d (BOSL2 adds 4 * slop to its diameter), one
  // mesh, bevelled where the screw enters. BOSL2 puts a teardrop at +Y: turn it to `tear`.
  module _clay_thread(d, pitch, h, tear, slop)
    rotate(is_undef(tear) ? 0 : tear - 90)
      threaded_rod(d = d, l = h, pitch = pitch, internal = true, bevel1 = false, bevel2 = true,
                   teardrop = !is_undef(tear), anchor = BOTTOM, $slop = slop, $fa = 4, $fs = 0.4);

  module _clay_round(d0, d1, h, tear) {
    if (is_undef(tear)) cylinder(h = h, d1 = d0, d2 = d1, $fs = 0.25, $fa = 5);
    else linear_extrude(height = h, scale = d1 / d0) polygon(_clay_teardrop(d0 / 2, tear));
  }

  // A flat faces +X.
  module _clay_hex(s, h) rotate(30) cylinder(h = h, d = s / cos(30), $fn = 6);

  // A circle with a 45° point toward `up`: one polygon, extruded once.
  function _clay_teardrop(r, up) =
    concat([[r * sqrt(2) * cos(up), r * sqrt(2) * sin(up)]],
           [for (a = [up + 45 : 7.5 : up + 315]) [r * cos(a), r * sin(a)]]);

  // The row [self, id, ...] for this object, or the only row for `id` outside Clay.
  function _clay_row(table, id) =
    let (hits = [for (row = table) if (row[1] == id && (row[0] == clay_self || clay_self == "")) row])
    len(hits) == 1 || (len(hits) > 1 && clay_self != "") ? hits[0] : undef;
  """

  # Only while the scene has a `thread` hole: including BOSL2 costs every part
  # about 0.14 s.
  @bosl2 """
  include <BOSL2/std.scad>
  include <BOSL2/threading.scad>
  """

  @version :crypto.hash(:sha256, @modules) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  @tables [
    negatives: "_clay_negatives",
    fixtures: "_clay_fixtures",
    objects: "_clay_objects",
    boxes: "_clay_boxes",
    holes: "_clay_holes",
    fit: "_clay_fit",
    laser: "_clay_laser"
  ]

  @doc "Changes whenever the generated modules do; cache keys include it."
  def version, do: @version

  def path(%Project{} = project), do: Project.path(project, "clay.scad")

  @doc """
  The `_clay_fit` row of a part that calls `clay_fit`: `[[id, [press, slip,
  free, hole, slop]]]`, the fit for the `print.material` of what the part ends
  up as (`Clay.Scene.owner/2`) on the default printer.
  """
  @spec fit_rows(Scene.t(), Object.t()) :: [list()]
  def fit_rows(scene, part), do: fit_rows(nil, scene, part)

  def fit_rows(project, %Scene{} = scene, %Object{} = part) do
    owner = Scene.owner(scene, part)
    fit = Settings.fit(project, nil, (Map.get(owner, :print) || %{})["material"])
    [[part.id, Enum.map(@fit_keys, &fit[&1])]]
  end

  @doc "Writes the library with these tables, unless the file already has exactly this content."
  def write(%Project{} = project, tables \\ %{}) do
    path = path(project)
    content = contents(tables, threads?(project))

    unless File.read(path) == {:ok, content} do
      File.mkdir_p!(Path.dirname(path))
      tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
      File.write!(tmp, content)
      File.rename!(tmp, path)
    end

    :ok
  end

  @doc """
  Writes an empty library when there is none, it predates the current modules,
  or it includes BOSL2 when the scene has no `thread` hole (or the other way
  round). A render calls it first, so every part renders with the include its
  holes need: a part's cache key doesn't cover this file.
  """
  def ensure(%Project{} = project) do
    case File.read(path(project)) do
      {:ok, "// clay.scad " <> @version <> _ = text} ->
        if String.contains?(text, @bosl2) == threads?(project), do: :ok, else: write(project)

      _ ->
        write(project)
    end
  end

  @doc "`-D` overrides that hand a render its rows, as `{:raw, literal}` values for `Clay.Scad`."
  def defines(tables) do
    for {key, var} <- @tables, rows = Map.get(tables, key, []), rows != [], into: %{} do
      {var, {:raw, table(key, rows)}}
    end
  end

  @doc "The `-D` override of the `clay_box` rows alone, even when there are none."
  def boxes_define(rows), do: %{@tables[:boxes] => {:raw, table(:boxes, rows)}}

  @doc "The library with empty tables and no BOSL2, as a part sees it outside any scene."
  def blank, do: contents(%{}, false)

  defp contents(tables, threads?) do
    assigns =
      Enum.map_join(@tables, "\n", fn {key, var} ->
        "#{var} = #{table(key, Map.get(tables, key, []))};"
      end)

    """
    // clay.scad #{@version}. Generated by Clay before every render: edits are overwritten.
    // See docs/SCENES.md, "Generated library". Use it with: include <.clay/clay.scad>
    #{if threads?, do: @bosl2}
    #{@modules}
    #{assigns}
    """
  end

  # Whether some hardware in the scene carves a `thread` hole.
  defp threads?(project) do
    case Scene.read(project) do
      {:ok, scene} ->
        Enum.any?(scene.objects, fn
          %Object{role: "hardware", source: %{"item" => item}, holes: %{} = holes} ->
            features = (Hardware.item(item) || %{})["features"] || %{}
            Enum.any?(Map.values(holes), &(features[&1]["type"] == "thread"))

          _ ->
            false
        end)

      _ ->
        false
    end
  end

  defp table(_key, []), do: "[]"

  defp table(key, rows) do
    "[\n" <> Enum.map_join(rows, ",\n", &("  " <> literal(row(key, &1)))) <> "\n]"
  end

  defp row(key, [self, id, m, stl]) when key in [:negatives, :fixtures],
    do: [self, id, Enum.chunk_every(m, 4), stl]

  defp row(:objects, [id, stl]), do: [id, stl]
  defp row(:holes, [self, id, m, shapes]), do: [self, id, Enum.chunk_every(m, 4), shapes]
  defp row(:fit, [self, values]), do: [self, values]
  defp row(:laser, [self, values]), do: [self, values]
  defp row(:boxes, [self, id, box, clearance]), do: [self, id, box, clearance]
  # A row from a render before clay_clearance: clay_clearance is undef until the next.
  defp row(:boxes, [self, id, box]), do: [self, id, box]

  @doc "An OpenSCAD literal for strings, numbers and nested lists. Floats keep 9 decimals."
  def literal(v) when is_binary(v), do: Jason.encode!(v)
  def literal(v) when is_list(v), do: "[" <> Enum.map_join(v, ", ", &literal/1) <> "]"
  def literal(v) when is_integer(v), do: Integer.to_string(v)
  def literal(nil), do: "undef"

  def literal(v) when is_float(v) do
    r = Float.round(v, 9)
    if r == 0.0, do: "0", else: :erlang.float_to_binary(r, [:short])
  end
end
