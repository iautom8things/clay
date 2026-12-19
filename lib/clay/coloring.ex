defmodule Clay.Coloring do
  @moduledoc """
  The Colors panel's model (docs/DESIGN.md 7.7): the strokes painted on one
  part this session, in plain terms, and the print_extras run they stand for
  (plugins/print_extras/manifest.json).

  A stroke is one click in Colors mode: a colour (a filament, or `erase` for
  the part's own colour) on a part of the mesh's part tree, named by a part
  rule (docs/PLUGINS.md 2.7):

      %{"color" => "#f7e6de", "material" => "pla", "name" => "PLA Basic Beige",
        "erase" => false, "part" => %{"at" => [x, y, z], "face" => 159823, ...}}

  The panel has no settings of its own. Apply is `to_args/1`, the
  `plugin_run` the agent would make: print_extras with `repaint`, which
  replaces the part's part-rule paint with the strokes, biggest part first:
  print_extras paints later over earlier, so smaller strokes sit on top of
  bigger ones, as the viewer draws them. Paint made
  any other way (a selection, a box, a colour volume) is `locked`: it stays
  under the strokes, and the viewer keeps its faces.

  Stored paint comes back as strokes (`open/1`), so a painted part reopens
  with the strokes that made it.
  """

  alias Clay.Filaments
  alias Clay.Plugins.Schema
  alias Clay.Scene.Object

  @plugin "print_extras"
  @materials ~w(pla pla_matte petg abs)
  @beige %{"color" => "#f7e6de", "material" => "pla", "name" => "PLA Basic Beige"}
  @jade_white %{"color" => "#ffffff", "material" => "pla", "name" => "PLA Basic Jade White"}
  @black %{"color" => "#000000", "material" => "pla", "name" => "PLA Basic Black"}
  @neutral_bases MapSet.new(["#e8e8e8", "#d3c1ac", "#c9ccd1", "#cccccc", "#f59e0b"])
  @ams 4
  # print_extras keeps at most this many face-paint entries on a part.
  @max_strokes 200

  @type color :: %{String.t() => String.t() | nil}
  @type t :: map()

  @doc "The plugin Apply runs."
  def plugin, do: @plugin

  @doc "Whether print_extras is installed."
  def available?, do: Clay.Plugins.get(@plugin) != nil

  @doc "How many filaments one AMS holds."
  def ams, do: @ams

  @doc "The materials paint can be in (print_extras' paint `material`)."
  def materials, do: @materials

  @doc """
  The part's stored paint, split: `strokes` are its part-rule entries in
  order (erasers included), `locked` the 1-based numbers of every other
  entry, as the paint view's owner bytes count them, and `held` the colours
  of the locked paint that some face still shows.
  """
  @spec open(Object.t()) :: map()
  def open(%Object{} = o) do
    base = base(o)

    {strokes, locked, held} =
      o
      |> paint()
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], []}, fn {entry, k}, {strokes, locked, held} ->
        cond do
          part_paint?(entry) -> {[stroke(entry, base) | strokes], locked, held}
          entry["erase"] == true or entry["count"] == 0 -> {strokes, [k | locked], held}
          true -> {strokes, [k | locked], [swatch(entry) | held]}
        end
      end)

    %{
      object: o.id,
      base: base,
      strokes: Enum.reverse(strokes),
      locked: Enum.reverse(locked),
      held: Enum.reverse(held)
    }
  end

  @doc """
  A new session on part `o`: its stored strokes, which the viewer replays
  once (`restore`), and the colour to paint with first. `kept` is a session
  the person closed without applying; it comes back while the part's stored
  paint is still what it started from.
  """
  @spec session(Clay.Scene.t(), Object.t(), t() | nil) :: t()
  def session(scene, %Object{} = o, kept \\ nil) do
    opened = open(o)

    fresh =
      Map.merge(opened, %{
        stored: opened.strokes,
        current: nil,
        picked: [],
        page: :main,
        tab: "filament",
        query: "",
        draft: nil,
        show: true,
        busy: false,
        command: nil,
        restore: opened.strokes,
        areas: stored_areas(o),
        changed: false,
        speck_mm2: 5.0,
        min_island_mm2: 0.0,
        target_filaments: @ams
      })

    session =
      case kept do
        %{object: id, stored: stored} when id == o.id and stored == opened.strokes ->
          %{
            fresh
            | strokes: kept.strokes,
              restore: kept.strokes,
              picked: kept.picked,
              current: kept.current,
              areas: kept.areas,
              speck_mm2: Map.get(kept, :speck_mm2, 5.0),
              min_island_mm2: Map.get(kept, :min_island_mm2, 0.0),
              target_filaments: Map.get(kept, :target_filaments, @ams)
          }

        _ ->
          fresh
      end

    %{session | current: session.current || first_color(scene, session)}
  end

  # The colour most recently used on this part, else the first one this project uses that
  # isn't the part's own, else a contrasting default (Jade White on colored parts, Black on
  # white, Beige on raw clay/neutral gray).
  defp first_color(scene, c) do
    last = c.strokes |> Enum.reject(&own?(&1, c.base)) |> List.last()
    used = Enum.find(used(scene), &(not own?(&1, c.base)))
    fallback = fallback_color(c.base["color"])
    named((last && swatch(last)) || used || fallback)
  end

  defp fallback_color(hex) when is_binary(hex) do
    down = String.downcase(hex)

    cond do
      MapSet.member?(@neutral_bases, down) -> @beige
      down == "#ffffff" -> @black
      true -> @jade_white
    end
  end

  defp fallback_color(_), do: @beige

  @doc """
  The session after the part's stored paint changed under it (the agent
  painted it, or History restored it): the stored strokes and the paint
  locked under them are the part's now. Strokes the person hasn't changed
  follow the stored ones (`restore`); strokes of their own stay, and
  `changed` says Apply replaces the new paint. Unchanged paint leaves the
  session as it is.
  """
  @spec rebase(t(), Object.t()) :: t()
  def rebase(c, %Object{} = o) do
    opened = open(o)
    mine? = dirty?(c)

    rebased = %{
      c
      | base: opened.base,
        locked: opened.locked,
        held: opened.held,
        stored: opened.strokes
    }

    cond do
      opened.strokes == c.stored ->
        rebased

      mine? ->
        %{rebased | changed: true}

      true ->
        %{
          rebased
          | strokes: opened.strokes,
            restore: opened.strokes,
            areas: stored_areas(o),
            changed: false
        }
    end
  end

  @doc """
  The strokes the viewer reports, checked: a list of strokes as `stroke/2`
  reads them, at most #{@max_strokes} with the paint locked under them, as
  print_extras counts its entries.
  """
  @spec put_strokes(t(), term()) :: {:ok, t()} | {:error, String.t()}
  def put_strokes(c, raw) do
    case read_all(c.base, raw, @max_strokes - length(c.locked)) do
      {:ok, strokes} -> {:ok, %{c | strokes: strokes}}
      {:error, errors} -> {:error, Enum.join(errors, "; ")}
    end
  end

  @doc """
  The strokes the agent proposes (`show_user`'s `color`), or the viewer
  sends: each a map with a `part` rule, a `color` (`#rrggbb`) and a
  `material`, or `"erase": true`. The material defaults to the part's own;
  a missing name comes from the filament catalog. Errors name the stroke.
  """
  @spec strokes(color(), term()) :: {:ok, [map()]} | {:error, [String.t()]}
  def strokes(base, raw), do: read_all(base, raw, @max_strokes)

  defp read_all(base, raw, room) when is_list(raw) do
    if length(raw) > room do
      {:error, [too_many(room)]}
    else
      {strokes, errors} =
        raw
        |> Enum.with_index()
        |> Enum.map(fn {s, i} -> read(base, s, "strokes[#{i}]") end)
        |> Enum.split_with(&match?({:ok, _}, &1))

      case errors do
        [] -> {:ok, Enum.map(strokes, &elem(&1, 1))}
        _ -> {:error, Enum.flat_map(errors, &elem(&1, 1))}
      end
    end
  end

  defp read_all(_base, _raw, _room), do: {:error, ["strokes must be a list"]}

  defp too_many(@max_strokes),
    do: "more than #{@max_strokes} strokes on one part: merge some colours"

  defp too_many(room),
    do:
      "more than #{room} strokes on one part, with #{@max_strokes - room} areas painted another way: merge some colours"

  defp read(base, %{"part" => part} = s, path) do
    erase = s["erase"] == true
    hex = if erase, do: base["color"], else: hex(s["color"])
    material = if erase, do: base["material"], else: material(s["material"], base)

    # The part rule checked as print_extras will check it, its path read as the stroke's.
    part_errors =
      for e <- Schema.region_errors(%{"include" => [%{"part" => part}]}, "@"),
          do: String.replace(e, "@.include[0]", path)

    errors =
      if(hex, do: [], else: ["#{path}.color must be #rrggbb"]) ++
        if(material,
          do: [],
          else: ["#{path}.material must be one of #{Enum.join(@materials, ", ")}"]
        ) ++ part_errors

    if errors == [] do
      stroke =
        %{"color" => hex, "material" => material, "erase" => erase, "part" => part}
        |> Map.put("name", name(material, hex) || nonblank(s["name"]))
        |> put_twin(s["twin"])

      {:ok, stroke}
    else
      {:error, errors}
    end
  end

  defp read(_base, s, path),
    do:
      {:error,
       [~s(#{path} must be {"part": {"at": [x, y, z], ...}, "color", ...}, not #{inspect(s)})]}

  defp put_twin(stroke, twin) when is_integer(twin), do: Map.put(stroke, "twin", twin)
  defp put_twin(stroke, _twin), do: stroke

  @doc """
  A colour the panel sends (`%{"color", "material", "name"}`), checked and
  named from the catalog, or nil. The material is a filament line's, or the
  part's own (a custom colour prints in it).
  """
  @spec color(t(), map()) :: color() | nil
  def color(c, %{"color" => raw} = params) do
    with hex when is_binary(hex) <- hex(raw),
         material when is_binary(material) <- material(params["material"], c.base) do
      named(%{"color" => hex, "material" => material, "name" => params["name"]})
    end
  end

  def color(_c, _params), do: nil

  @doc """
  Paint with `to` (a `color/2`) next: it becomes the current colour and
  joins the palette. While replacing a colour (`page: {:replace, key}`) the
  viewer recolours that colour's strokes (`swap/3`) and reports them, so the
  pick only leaves the page.
  """
  @spec pick(t(), color()) :: t()
  def pick(%{page: {:replace, _from}} = c, _to), do: %{c | page: :main, draft: nil}

  def pick(c, to), do: %{c | current: to, picked: uniq(c.picked ++ [to]), page: :main, draft: nil}

  @doc """
  The viewer's recolour command for replacing colour `from` with `to`:
  `%{from: %{"color", "material"}, to: %{"color", "material", "name", "erase"}}`.
  """
  @spec swap(t(), String.t(), color()) :: map()
  def swap(c, from, to) do
    [material, hex] = String.split(from, "-", parts: 2)

    %{
      from: %{"color" => "#" <> hex, "material" => material},
      to: Map.put(to, "erase", own?(to, c.base))
    }
  end

  @doc "No strokes."
  @spec clear(t()) :: t()
  def clear(c), do: %{c | strokes: [], areas: %{}, min_island_mm2: 0.0}

  @doc "Updates the Colors panel's simplify controls (`speck_mm2` or `target_filaments`)."
  @spec put_simplify(t(), String.t(), term()) :: t()
  def put_simplify(c, "speck_mm2", raw) do
    case parse_float(raw) do
      {:ok, v} -> %{c | speck_mm2: v |> max(0.5) |> min(100.0) |> Float.round(1)}
      :error -> c
    end
  end

  def put_simplify(c, "target_filaments", raw) do
    case parse_float(raw) do
      {:ok, v} -> %{c | target_filaments: v |> round() |> max(2) |> min(8)}
      :error -> c
    end
  end

  def put_simplify(c, _field, _raw), do: c

  @doc """
  Removes tiny painted strokes below `min_area_mm2` and sets `min_island_mm2` so
  both the viewer and print_extras merge isolated painted triangles below that
  area into their surrounding filament colour.
  """
  @spec clean_specks(t(), number()) :: t()
  def clean_specks(c, min_area_mm2 \\ nil) do
    threshold =
      case min_area_mm2 do
        n when is_number(n) and n > 0 -> Float.round(n * 1.0, 1)
        _ -> Map.get(c, :speck_mm2, 5.0)
      end

    strokes =
      Enum.reject(c.strokes, fn s ->
        not s["erase"] and
          is_number(get_in(s, ["part", "area_mm2"])) and
          get_in(s, ["part", "area_mm2"]) < threshold
      end)

    %{c | strokes: strokes, min_island_mm2: threshold, areas: prune_areas(c.areas, strokes)}
  end

  @doc """
  Reduces the part's painted strokes to at most `max_filaments` total filaments
  (counting the part's own base colour as 1 slot), keeping the largest painted
  colours by surface area (or stroke count) and merging excess colours into their
  perceptually nearest kept colour in CIE L*a*b*.
  """
  @spec simplify(t(), pos_integer() | nil) :: t()
  def simplify(c, max_filaments \\ nil) do
    limit =
      case max_filaments do
        n when is_integer(n) and n >= 1 -> n
        _ -> Map.get(c, :target_filaments, @ams)
      end

    keep_painted = max(0, limit - 1)
    groups = Enum.group_by(Enum.reject(c.strokes, &(&1["erase"] or own?(&1, c.base))), &key/1)

    if map_size(groups) <= keep_painted do
      c
    else
      ranked =
        groups
        |> Enum.map(fn {k, list} ->
          score =
            case c.areas && c.areas[k] do
              mm2 when is_number(mm2) and mm2 > 0 -> mm2
              _ -> Enum.reduce(list, 0.0, &(stroke_weight(&1) + &2))
            end

          {k, score, hd(list) |> swatch() |> named()}
        end)
        |> Enum.sort_by(fn {k, score, _swatch} -> {-score, k} end)

      kept = Enum.take(ranked, keep_painted)
      kept_keys = MapSet.new(kept, &elem(&1, 0))
      candidates = [{:base, c.base} | Enum.map(kept, fn {_k, _s, sw} -> {:swatch, sw} end)]

      remap =
        for {k, _score, sw} <- ranked, not MapSet.member?(kept_keys, k), into: %{} do
          best =
            Enum.min_by(candidates, fn {kind, target} ->
              {Filaments.color_distance(sw["color"], target["color"]),
               if(kind == :base, do: 0, else: 1)}
            end)

          {k, best}
        end

      strokes =
        Enum.flat_map(c.strokes, fn s ->
          k = key(s)

          case Map.get(remap, k) do
            nil ->
              [s]

            {:base, _} ->
              []

            {:swatch, target} ->
              [
                s
                |> Map.put("color", target["color"])
                |> Map.put("material", target["material"])
                |> Map.put("name", target["name"])
                |> Map.put("erase", false)
              ]
          end
        end)

      %{c | strokes: strokes, areas: remap_areas(c.areas, remap)}
    end
  end

  @doc "Whether the strokes (or active speck cleanup) differ from what is stored, so Apply has something to do."
  @spec dirty?(t()) :: boolean()
  def dirty?(c) do
    params(c.strokes, c.base) != params(c.stored, c.base) or
      (is_number(Map.get(c, :min_island_mm2)) and Map.get(c, :min_island_mm2) > 0)
  end

  @doc """
  The colours to paint with, each `%{"color", "material", "name", "own"}`:
  this part's paint (its stored strokes, the paint locked under them, the
  strokes now), the colours picked this session and the current one, then
  every colour the project uses (each part's own and its paint). The order
  holds while painting: a colour picked, then painted, keeps its place.
  `own` marks the part's own colour.
  """
  @spec palette(Clay.Scene.t(), t()) :: [map()]
  def palette(scene, c) do
    (painted(c.stored) ++ c.held ++ painted(c.strokes) ++ c.picked ++ [c.current] ++ used(scene))
    |> Enum.reject(&is_nil/1)
    |> uniq()
    |> Enum.map(&(&1 |> named() |> Map.put("own", own?(&1, c.base))))
  end

  @doc """
  The colours the print uses with this session: its strokes', the paint
  locked under them, then every part's own and its paint.
  """
  @spec in_project(Clay.Scene.t(), t()) :: [map()]
  def in_project(scene, c),
    do: (painted(c.strokes) ++ c.held ++ used(scene)) |> uniq() |> Enum.map(&named/1)

  @doc """
  Every colour the project uses: each part's own colour and its paint
  filaments, in scene order.
  """
  @spec used(Clay.Scene.t()) :: [map()]
  def used(scene) do
    for %Object{role: "part"} = o <- scene.objects,
        c <- [base(o) | filaments(o)],
        do: named(c)
  end

  @doc """
  How many filaments the print takes with this session applied: every
  part's own colour and paint, with this part's paint being the locked
  paint plus the strokes.
  """
  @spec filament_count(Clay.Scene.t(), t()) :: non_neg_integer()
  def filament_count(scene, c) do
    others =
      for %Object{role: "part"} = o <- scene.objects,
          o.id != c.object,
          f <- [base(o) | filaments(o)],
          do: f

    mine = [c.base | c.held] ++ painted(c.strokes)

    (others ++ mine) |> uniq() |> length()
  end

  @doc """
  The panel's "On this part" rows: one per colour the strokes paint, in the
  order first used, with how many strokes and, when known, the share of the
  part it covers. Erasers and paint in the part's own colour aren't rows.
  """
  @spec rows(t()) :: [map()]
  def rows(c) do
    total = c.strokes |> Enum.map(&get_in(&1, ["part", "part_mm2"])) |> Enum.find(&is_number/1)

    c.strokes
    |> Enum.reject(&(&1["erase"] or own?(&1, c.base)))
    |> Enum.group_by(&key/1)
    |> Enum.map(fn {k, [first | _] = strokes} ->
      mm2 = c.areas && c.areas[k]

      first
      |> swatch()
      |> named()
      |> Map.merge(%{
        "key" => k,
        "strokes" => length(strokes),
        "share" =>
          if(is_number(mm2) and is_number(total) and total > 0, do: min(mm2 / total, 1.0))
      })
    end)
    |> Enum.sort_by(fn r -> Enum.find_index(c.strokes, &(key(&1) == r["key"])) end)
  end

  @doc """
  The painted area per colour the viewer reports with its strokes
  (`[%{"color", "material", "area_mm2"}]`), keyed like `key/1`; nil when it
  sent none. An entry in no paint material is left out.
  """
  @spec areas(term()) :: %{String.t() => number()} | nil
  def areas(list) when is_list(list) do
    for %{"area_mm2" => mm2} = a <- list,
        is_number(mm2),
        hex = hex(a["color"]),
        is_binary(hex),
        material = a["material"] || "pla",
        material in @materials,
        reduce: %{} do
      acc -> Map.update(acc, key(%{"color" => hex, "material" => material}), mm2, &(&1 + mm2))
    end
  end

  def areas(_), do: nil

  @doc """
  The `plugin_run` arguments that apply the session: print_extras on the part
  with `repaint`, so the strokes replace its part-rule paint, biggest part
  first; equal parts keep their order. When stray-speck cleanup is active,
  includes `simplify.min_island_mm2` so print_extras cleans isolated triangles.
  """
  @spec to_args(t()) :: map()
  def to_args(c) do
    base_params = %{"repaint" => true, "paint" => params(c.strokes, c.base)}
    min_mm2 = Map.get(c, :min_island_mm2, 0.0)

    params =
      if is_number(min_mm2) and min_mm2 > 0,
        do: Map.put(base_params, "simplify", %{"min_island_mm2" => min_mm2}),
        else: base_params

    %{
      "plugin" => @plugin,
      "inputs" => %{"object" => c.object},
      "params" => params
    }
  end

  defp params(strokes, base) do
    strokes
    |> Enum.sort_by(&part_area/1, :desc)
    |> Enum.map(&param(&1, base))
  end

  # A rule without an area is the natural part at its point, which the viewer
  # sizes when it opens: until then it goes under the rest.
  defp part_area(%{"part" => %{"area_mm2" => mm2}}) when is_number(mm2), do: mm2
  defp part_area(_), do: :infinity

  @doc """
  One stroke as a print_extras paint entry. An eraser is paint in the part's
  own colour and material (`same`), which print_extras keeps as an eraser.
  """
  @spec param(map(), color()) :: map()
  def param(stroke, base) do
    {color, material} =
      if stroke["erase"],
        do: {base["color"], "same"},
        else:
          {stroke["color"],
           if(stroke["material"] in @materials, do: stroke["material"], else: "same")}

    %{
      "color" => color,
      "material" => material,
      "region" => %{"include" => [%{"part" => stroke["part"]}]}
    }
  end

  @doc "The part's own colour and material, which an eraser paints."
  @spec base(Object.t()) :: color()
  def base(%Object{} = o) do
    %{
      "color" => String.downcase(o.color || Object.default_color("part")),
      "material" => (o.print || %{})["material"] || "pla"
    }
  end

  @doc ~s(A colour's id in the panel: "pla-f7e6de".)
  @spec key(map()) :: String.t()
  def key(%{"color" => "#" <> hex, "material" => material}),
    do: "#{material}-#{String.downcase(hex)}"

  def key(%{"color" => hex, "material" => material}), do: "#{material}-#{hex}"

  @doc ~s(The catalog's name for a colour, "PLA Basic Beige", or nil.)
  @spec name(String.t() | nil, String.t() | nil) :: String.t() | nil
  def name(material, hex) when is_binary(material) and is_binary(hex) do
    case Filaments.find(material, hex) do
      %{"line" => line, "name" => name} -> "#{line} #{name}"
      nil -> nil
    end
  end

  def name(_material, _hex), do: nil

  @doc """
  A colour's name in two lines, as a chip shows it: the line ("PLA Basic")
  and the colour ("Beige"); a colour the catalog doesn't have shows its hex.
  """
  @spec label(map()) :: {String.t(), String.t()}
  def label(%{"color" => hex, "material" => material} = c) do
    line = Enum.find(Filaments.lines(), &(&1["material"] == material))
    line_name = (line && line["line"]) || material |> String.replace("_", " ") |> String.upcase()

    case {Filaments.find(material, hex), c["name"]} do
      {%{"name" => name}, _} -> {line_name, name}
      {nil, name} when is_binary(name) and name not in ["", "Custom color"] -> {line_name, name}
      {nil, _} -> {line_name, String.upcase(hex)}
    end
  end

  # ---- stored paint ----------------------------------------------------------------

  defp paint(%Object{print: %{} = print}) do
    case get_in(print, ["extras", @plugin, "paint"]) do
      paint when is_list(paint) -> Enum.filter(paint, &is_map/1)
      _ -> []
    end
  end

  defp paint(_o), do: []

  # The colours a part's paint adds to the print (erasers add none).
  defp filaments(o) do
    for %{"color" => "#" <> _} = e <- paint(o), e["erase"] != true, do: swatch(e)
  end

  # What Colors mode makes: a paint entry whose region is exactly one part rule (as
  # print_extras' part_paint reads it).
  defp part_paint?(%{"volume" => v}) when is_binary(v) and v != "", do: false

  defp part_paint?(%{"region" => %{"include" => [%{"part" => %{}} = rule]} = region}),
    do:
      map_size(rule) == 1 and Map.keys(region) -- ~w(include exclude) == [] and
        region["exclude"] in [nil, []]

  defp part_paint?(_entry), do: false

  defp stroke(entry, base) do
    erase = entry["erase"] == true
    c = if erase, do: base, else: swatch(entry)
    [%{"part" => part}] = entry["region"]["include"]

    %{
      "color" => c["color"],
      "material" => c["material"],
      "name" => name(c["material"], c["color"]),
      "erase" => erase,
      "part" => part
    }
  end

  # The painted area per colour as print_extras stored it: each entry's faces after
  # later paint took its share, so the sum is what shows.
  defp stored_areas(o) do
    for %{"area_mm2" => mm2} = e <- paint(o),
        part_paint?(e),
        e["erase"] != true,
        is_number(mm2),
        reduce: %{} do
      acc -> Map.update(acc, key(swatch(e)), mm2, &(&1 + mm2))
    end
  end

  # ---- colours ---------------------------------------------------------------------

  defp swatch(%{"color" => hex, "material" => material}) when is_binary(hex),
    do: %{"color" => String.downcase(hex), "material" => material || "pla"}

  defp swatch(%{"color" => hex}) when is_binary(hex),
    do: %{"color" => String.downcase(hex), "material" => "pla"}

  defp swatch(_), do: nil

  defp named(%{"color" => hex, "material" => material} = c),
    do: %{
      "color" => hex,
      "material" => material,
      "name" => name(material, hex) || nonblank(c["name"])
    }

  defp painted(strokes), do: for(s <- strokes, !s["erase"], do: swatch(s))

  defp nonblank(name) when is_binary(name) and name != "", do: name
  defp nonblank(_), do: nil

  defp own?(c, base), do: c["color"] == base["color"] and c["material"] == base["material"]

  defp uniq(colors), do: Enum.uniq_by(colors, &key/1)

  defp hex("#" <> rest = hex) when byte_size(rest) == 6 do
    if String.match?(rest, ~r/\A[0-9a-fA-F]{6}\z/), do: String.downcase(hex)
  end

  defp hex(_), do: nil

  # A filament line's material, or the part's own (a custom colour prints in it).
  defp material(m, _base) when m in @materials, do: m
  defp material(m, %{"material" => own}) when m in [nil, "same"] or m == own, do: own
  defp material(_m, _base), do: nil

  defp stroke_weight(%{"part" => %{"area_mm2" => mm2}}) when is_number(mm2) and mm2 > 0,
    do: mm2 * 1.0

  defp stroke_weight(_), do: 1.0

  defp prune_areas(nil, _strokes), do: nil

  defp prune_areas(areas, strokes) when is_map(areas) do
    kept = MapSet.new(Enum.reject(strokes, & &1["erase"]), &key/1)
    Map.filter(areas, fn {k, _} -> MapSet.member?(kept, k) end)
  end

  defp remap_areas(nil, _remap), do: nil

  defp remap_areas(areas, remap) when is_map(areas) do
    Enum.reduce(areas, %{}, fn {k, mm2}, acc ->
      case Map.get(remap, k) do
        nil -> Map.update(acc, k, mm2, &(&1 + mm2))
        {:base, _} -> acc
        {:swatch, target} -> Map.update(acc, key(target), mm2, &(&1 + mm2))
      end
    end)
  end

  defp parse_float(n) when is_number(n), do: {:ok, n * 1.0}

  defp parse_float(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> {:ok, f}
      :error -> :error
    end
  end

  defp parse_float(_), do: :error
end
