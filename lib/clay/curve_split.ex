defmodule Clay.CurveSplit do
  @moduledoc """
  The Curve split panel's model (docs/DESIGN.md 7.7, split-DESIGN 4.5): which
  piece is marked, what Generating found, and the curve_split plugin's
  params they stand for (plugins/curve_split/manifest.json).

  Three steps: `:mark` (tap the piece, or draw a curve round it), `:surface`
  (the cut surface and the plug, from the preview `Clay.CurveSplit.Preview`
  made on Continue) and `:cut` (the plugin run). The viewer marks; the panel
  keeps what it sent back (`put_mark/2`).

  The panel has no settings of its own. A seed is a part rule plus `keep`
  (docs/PLUGINS.md 2.7, 8.1), a curve is closed loops of points, and every
  control is a plugin param, so Start cut is `to_args/1`, the `plugin_run`
  the agent would make. `0` keeps its manifest meaning, "auto", until Start
  cut, which sends the area, height and side the panel shows (`effective/1`),
  so what the person sees is what is cut.

  The preview is asked once per marking and fit (`preview_params/1`): its
  stops carry both sides' room, so height, area and the side change nothing
  Python has to recompute. Taper and the gap do: the stops depend on them,
  and `stale?/1` says when to ask again.
  """

  @plugin "curve_split"
  @steps ["Mark the piece", "Adjust cut surface", "Cut"]

  # The manifest owns the params' defaults and limits.
  @manifest Path.join([__DIR__, "..", "..", "plugins", "curve_split", "manifest.json"])
  @external_resource @manifest
  @schema @manifest |> File.read!() |> Jason.decode!() |> get_in(["params", "properties"])
  @params Map.new(
            ~w(fill height taper area fit tolerance plug_on magnet magnet_diameter magnet_depth peg_size),
            &{&1, @schema[&1]["default"]}
          )
  @fits @schema["fit"]["enum"]
  @magnets @schema["magnet"]["enum"]
  @magnet_presets %{
    "magnet_6x2" => {6.0, 2.0, "6×2 mm"},
    "magnet_6x3" => {6.0, 3.0, "6×3 mm"},
    "magnet_8x3" => {8.0, 3.0, "8×3 mm"},
    "magnet_10x2" => {10.0, 2.0, "10×2 mm"},
    "magnet_10x3" => {10.0, 3.0, "10×3 mm"},
    "magnet_12x3" => {12.0, 3.0, "12×3 mm"}
  }
  @max_height @schema["height"]["maximum"]
  @max_taper @schema["taper"]["maximum"]
  @max_tolerance @schema["tolerance"]["maximum"]
  @max_magnet_d @schema["magnet_diameter"]["maximum"]
  @max_magnet_depth @schema["magnet_depth"]["maximum"]
  @max_peg_size @schema["peg_size"]["maximum"]
  @max_seeds @schema["seeds"]["maxItems"]
  @max_loops @schema["curve"]["maxItems"]
  @max_points @schema["curve"]["items"]["maxItems"]

  @default_fit %{"press" => 0.05, "slip" => 0.2, "free" => 0.4, "source" => "default"}

  # plug.py: the shortest plug, the tallest auto picks; auto's largest stop; the least gap
  # a tapered plug seats at. The panel's own: the least gap the slider offers.
  @min_height 2.0
  @auto_height 5.0
  @auto_stop 4
  @xy_error 0.1
  @min_tolerance 0.05

  @type t :: map()

  @doc "The plugin Start cut runs."
  def plugin, do: @plugin

  @doc "Whether the curve_split plugin is installed."
  def available?, do: Clay.Plugins.get(@plugin) != nil

  @doc "The stepper's labels."
  def steps, do: @steps

  @doc "The plugin params the panel starts from: the manifest's defaults."
  def defaults, do: @params

  @doc "The shortest plug the plugin makes, in mm."
  def min_height, do: @min_height

  @doc "The least gap a tapered plug seats at, in mm."
  def xy_error, do: @xy_error

  @doc "The least gap the Tolerance slider offers, in mm."
  def min_tolerance, do: @min_tolerance

  @doc "The steepest taper the plugin takes, in degrees."
  def max_taper, do: @max_taper

  @doc "Disc magnet presets for the Magnet pocket connector (`{label, value}` for `picker`)."
  def magnet_presets do
    for id <- ~w(magnet_6x2 magnet_6x3 magnet_8x3 magnet_10x2 magnet_10x3 magnet_12x3) do
      {_d, _t, label} = @magnet_presets[id]
      {label, id}
    end ++ [{"Custom", "custom"}]
  end

  @doc """
  A panel on part `o` (`%{id, name}`), on step 1 with nothing marked.
  Options: `fit` (`Clay.Settings.fit/3`: press, slip, free, source) and
  `printer` (`%{"id", "title"}`, for the fit's footnote).
  """
  @spec new(map(), keyword()) :: t()
  def new(%{id: id} = o, opts \\ []) do
    %{
      object: id,
      name: Map.get(o, :name) || id,
      step: :mark,
      method: :tap,
      sign: :take,
      snap: true,
      seeds: [],
      curve: [],
      mark: nil,
      preview: nil,
      params: @params,
      fit: Map.merge(@default_fit, opts[:fit] || %{}),
      printer: opts[:printer],
      busy: nil,
      confirm: false,
      error: nil,
      command: nil,
      restore: true
    }
  end

  # ---- the panel's form -------------------------------------------------------

  @doc """
  Casts one field of the panel's form onto the state. Unknown fields and
  values that don't parse leave it as it was. `area` is a stop number (1
  to 6) and needs the preview's stops; `tolerance` at one of the fits'
  gaps becomes that fit; `plug_on` takes only a side with room.
  """
  @spec put(t(), String.t(), term()) :: t()
  def put(state, field, raw)

  def put(state, "method", m) when m in ~w(tap draw) do
    method = String.to_existing_atom(m)

    if method == state.method,
      do: state,
      else: %{state | method: method, mark: nil, confirm: false, error: nil}
  end

  def put(state, "sign", s) when s in ~w(take keep),
    do: %{state | sign: String.to_existing_atom(s)}

  def put(state, "snap", raw), do: %{state | snap: raw in [true, "true", "on"]}

  def put(state, "fill", f) when f in ~w(planar bulge magnet pentagon) do
    if f == "bulge" and not bulge?(state), do: state, else: set(state, "fill", f)
  end

  def put(state, "magnet", preset) when preset in @magnets do
    if preset == "custom" do
      set(state, "magnet", preset)
    else
      %{
        state
        | params:
            state.params
            |> Map.put("magnet", preset)
            |> Map.put("magnet_diameter", 0)
            |> Map.put("magnet_depth", 0)
      }
    end
  end

  def put(state, "magnet_diameter", raw) do
    case num(raw) do
      {:ok, d} ->
        d = d |> max(2.0) |> min(@max_magnet_d) |> round_to(1)

        %{
          state
          | params: state.params |> Map.put("magnet", "custom") |> Map.put("magnet_diameter", d)
        }

      :error ->
        state
    end
  end

  def put(state, "magnet_depth", raw) do
    case num(raw) do
      {:ok, d} ->
        d = d |> max(0.5) |> min(@max_magnet_depth) |> round_to(1)

        %{
          state
          | params: state.params |> Map.put("magnet", "custom") |> Map.put("magnet_depth", d)
        }

      :error ->
        state
    end
  end

  def put(state, "peg_size", raw) do
    case num(raw) do
      {:ok, s} -> set(state, "peg_size", s |> max(3.0) |> min(@max_peg_size) |> round_to(1))
      :error -> state
    end
  end

  def put(state, "height", raw) do
    case num(raw) do
      {:ok, h} -> set(state, "height", h |> max(@min_height) |> min(@max_height) |> round_to(1))
      :error -> state
    end
  end

  def put(state, "taper", raw) do
    case num(raw) do
      {:ok, t} -> set(state, "taper", t |> max(0) |> min(@max_taper) |> round())
      :error -> state
    end
  end

  def put(state, "area", raw) do
    with {:ok, n} <- num(raw),
         %{} = s <- Enum.find(raw_stops(state), &(&1["stop"] == round(n))) do
      set(state, "area", s["area_pct"])
    else
      _ -> state
    end
  end

  def put(state, "tolerance", raw) do
    case num(raw) do
      {:ok, t} ->
        t = t |> max(@min_tolerance) |> min(@max_tolerance) |> round_to(2)

        case Enum.find(@fits, &(gap(state.fit, &1) == t)) do
          nil -> %{state | params: %{state.params | "tolerance" => t}}
          fit -> %{state | params: %{state.params | "fit" => fit, "tolerance" => 0}}
        end

      :error ->
        state
    end
  end

  def put(state, "fit", f) when f in @fits,
    do: %{state | params: %{state.params | "fit" => f, "tolerance" => 0}}

  def put(state, "plug_on", side) when side in ~w(auto piece rest) do
    if side == "auto" or state.params["fill"] == "pentagon" or side_ok(state, side) == :ok,
      do: set(state, "plug_on", side),
      else: state
  end

  def put(state, _field, _raw), do: state

  @doc "A slider's reset: back to what auto picks (0 for height, area and the gap)."
  @spec reset(t(), String.t()) :: t()
  def reset(state, "taper"), do: set(state, "taper", @params["taper"])

  def reset(state, field)
      when field in ~w(height area tolerance magnet_diameter magnet_depth peg_size),
      do: set(state, field, 0)

  def reset(state, _field), do: state

  defp set(state, key, value), do: %{state | params: Map.put(state.params, key, value)}

  # ---- the marking --------------------------------------------------------------

  @doc """
  The viewer's marking (`viewer:curve_split_mark`): `method`, `seeds`,
  `curve` (the closed loops), `drawing` (the points of the loop being drawn),
  `closed`, `attached` and `piece` (`count`, `size`, `share`).
  `{:ok, state}` or `{:error, why}` when it doesn't hold.
  """
  @spec put_mark(t(), map()) :: {:ok, t()} | {:error, String.t()}
  def put_mark(state, params) when is_map(params) do
    with {:ok, seeds} <- seeds(params["seeds"]),
         {:ok, curve} <- curve(params["curve"]) do
      method =
        case params["method"] do
          "draw" -> :draw
          "tap" -> :tap
          _ -> state.method
        end

      mark = %{
        closed: params["closed"] == true,
        drawing: count(params["drawing"]),
        attached: count(params["attached"]),
        piece: piece(params["piece"])
      }

      changed = seeds != state.seeds or curve != state.curve

      {:ok,
       %{
         state
         | method: method,
           seeds: seeds,
           curve: curve,
           mark: mark,
           confirm: state.confirm and not changed,
           error: if(changed, do: nil, else: state.error)
       }}
    end
  end

  def put_mark(_state, _params), do: {:error, "The marking must be an object."}

  @doc """
  Seeds as the plugin takes them: `at` plus `keep`, and the part rule's
  `face`, `area_mm2`, `part_mm2` and `stl_sha256` when given.
  """
  @spec seeds(term()) :: {:ok, [map()]} | {:error, String.t()}
  def seeds(nil), do: {:ok, []}

  def seeds(list) when is_list(list) and length(list) <= @max_seeds do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {s, i}, {:ok, acc} ->
      case seed(s) do
        {:ok, seed} -> {:cont, {:ok, [seed | acc]}}
        :error -> {:halt, {:error, "seeds[#{i}] needs at, a point [x, y, z] in mm."}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  def seeds(list) when is_list(list), do: {:error, "At most #{@max_seeds} taps mark a piece."}
  def seeds(_), do: {:error, "seeds must be a list."}

  defp seed(%{"at" => at} = s) do
    with {:ok, at} <- point(at) do
      rule =
        s
        |> Map.take(~w(face area_mm2 part_mm2 stl_sha256))
        |> Enum.filter(fn
          {"face", f} -> is_integer(f) and f >= 0
          {"stl_sha256", h} -> is_binary(h) and String.match?(h, ~r/\A[0-9a-f]{64}\z/)
          {_area, a} -> is_number(a) and a > 0
        end)
        |> Map.new()

      {:ok, Map.merge(rule, %{"at" => at, "keep" => s["keep"] == true})}
    end
  end

  defp seed(_), do: :error

  @doc "A curve as the plugin takes it: loops of 3 to 128 points; an open loop is kept as drawn."
  @spec curve(term()) :: {:ok, [[[number()]]]} | {:error, String.t()}
  def curve(nil), do: {:ok, []}

  def curve(loops) when is_list(loops) and length(loops) <= @max_loops do
    Enum.reduce_while(loops, {:ok, []}, fn loop, {:ok, acc} ->
      points = if is_list(loop), do: Enum.map(loop, &point/1), else: [:error]

      cond do
        Enum.any?(points, &(&1 == :error)) ->
          {:halt, {:error, "A curve is loops of points [x, y, z] in mm."}}

        length(points) > @max_points ->
          {:halt, {:error, "A curve takes at most #{@max_points} points: close it sooner."}}

        true ->
          {:cont, {:ok, acc ++ [Enum.map(points, fn {:ok, p} -> p end)]}}
      end
    end)
  end

  def curve(loops) when is_list(loops), do: {:error, "At most #{@max_loops} curves mark a piece."}
  def curve(_), do: {:error, "curve must be a list of loops."}

  defp point([x, y, z] = p) when is_number(x) and is_number(y) and is_number(z), do: {:ok, p}
  defp point(_), do: :error

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_), do: 0

  defp piece(%{"count" => count} = p) when is_integer(count),
    do: %{count: count, size: size(p["size"]), share: share(p["share"])}

  defp piece(_), do: nil

  # What the chip shows, within what a part can be: the viewer sends it, and the words
  # under it can't format any number.
  defp size([_, _, _] = size),
    do: if(Enum.all?(size, &(is_number(&1) and &1 >= 0 and &1 < 1.0e6)), do: size)

  defp size(_), do: nil

  defp share(s) when is_number(s) and s >= 0 and s <= 1, do: s
  defp share(_), do: nil

  @doc """
  The marking the plugin gets: the seeds (taps), or the curve, whose seeds
  only choose the side; only closed loops of a curve count.
  """
  @spec marking(t()) :: map()
  def marking(%{method: :draw} = state) do
    loops = Enum.filter(state.curve, &(length(&1) >= 3))
    sides = if state.seeds == [], do: %{}, else: %{"seeds" => state.seeds}
    Map.put(sides, "curve", loops)
  end

  def marking(state), do: %{"seeds" => state.seeds}

  @doc "Taps that take something off: the piece needs at least one."
  @spec takes(t()) :: non_neg_integer()
  def takes(state), do: Enum.count(state.seeds, &(!&1["keep"]))

  # ---- the preview -----------------------------------------------------------

  @doc """
  The params Generating runs with: the marking and what the stops depend
  on (taper, fit, tolerance). Height, area and the side are left to auto,
  so moving them never asks again.
  """
  @spec preview_params(t()) :: map()
  def preview_params(state) do
    state
    |> marking()
    |> Map.merge(Map.take(state.params, ~w(taper fit tolerance)))
    |> Map.merge(%{"fill" => "bulge", "plug_on" => "auto"})
  end

  @flat_piece_error "Select more faces or switch to Draw a curve so the piece has real thickness."

  @doc "Plain guidance when a Curve split selection is flat or non-manifold."
  @spec flat_piece_error() :: String.t()
  def flat_piece_error, do: @flat_piece_error

  @doc "Whether the tapped piece selection is a flat single-face patch with zero thickness."
  @spec flat_piece?(t()) :: boolean()
  def flat_piece?(%{method: :tap, mark: %{piece: %{size: [dx, dy, dz]}}})
      when is_number(dx) and is_number(dy) and is_number(dz) do
    min(dx, min(dy, dz)) < 0.1 and max(dx, max(dy, dz)) > 0
  end

  def flat_piece?(_state), do: false

  @doc "Rewrites raw Python manifold/solid errors into plain actionable guidance."
  @spec humanize_error(String.t() | nil) :: String.t()
  def humanize_error(msg) when is_binary(msg) do
    if String.match?(msg, ~r/not a closed solid|Error\.NotManifold|NotManifold/i),
      do: @flat_piece_error,
      else: msg
  end

  def humanize_error(_), do: "Couldn't find the cut."

  @doc """
  Puts the preview Generating made (`%{base, result, request}`, `request`
  the `preview_params/1` it ran with). An `ok` preview for what is marked now
  moves step 1 on to step 2, unless it added seams the person hasn't seen
  yet (`confirm`); a refusal stays where it was with its text. A preview for
  marks changed since stays on step 1.
  """
  @spec put_preview(t(), map()) :: t()
  def put_preview(state, %{result: result} = preview) do
    state = %{state | preview: preview, busy: nil, command: nil}

    cond do
      state.step == :mark and stale?(state) ->
        %{state | error: nil}

      result["ok"] != true ->
        %{state | error: humanize_error(get_in(result, ["refusal", "text"]))}

      state.step == :mark and added(state) > 0 and not state.confirm ->
        %{state | confirm: true, error: nil}

      true ->
        accept(%{state | error: nil})
    end
  end

  @doc """
  On to step 2 with the preview there, the seams it added accepted. Where no
  plug fits, `effective/1` shows Planar fill without touching the person's
  choice, so a later marking with room gets its plug back.
  """
  @spec accept(t()) :: t()
  def accept(state), do: %{state | step: :surface, confirm: false}

  @doc "Whether the preview no longer matches what the panel would ask now."
  @spec stale?(t()) :: boolean()
  def stale?(%{preview: %{request: request}} = state), do: request != preview_params(state)
  def stale?(_state), do: true

  @doc "The seams Generating added where the piece still touched the rest."
  @spec added(t()) :: non_neg_integer()
  def added(state), do: Enum.count(seams(state), & &1["added"])

  defp seams(%{preview: %{result: %{"seams" => seams}}}) when is_list(seams), do: seams
  defp seams(_state), do: []

  defp auto(%{preview: %{result: %{"ok" => true, "auto" => auto}}}), do: auto
  defp auto(_state), do: nil

  defp raw_stops(%{preview: %{result: %{"ok" => true, "stops" => stops}}}) when is_list(stops),
    do: stops

  defp raw_stops(_state), do: []

  @doc "Whether a plug fits anywhere: Bulge fill is possible."
  @spec bulge?(t()) :: boolean()
  def bulge?(state) do
    case auto(state) do
      nil -> true
      _ -> Enum.any?(~w(piece rest), &(side_stop(state, &1) != nil))
    end
  end

  @doc "Why Bulge fill isn't possible, from the preview."
  @spec no_bulge(t()) :: String.t() | nil
  def no_bulge(state) do
    if bulge?(state),
      do: nil,
      else: blank((auto(state) || %{})["why"]) || "No room for a plug."
  end

  @doc "Whether the plug can go on `side`, and why not."
  @spec side_ok(t(), String.t()) :: :ok | {:error, String.t()}
  def side_ok(state, side) do
    if auto(state) == nil or side_stop(state, side) != nil,
      do: :ok,
      else: {:error, "No room for a plug on the #{side_word(side)}"}
  end

  # The stop auto takes on `side`: the preview's own on the side it chose, else as plug.py
  # picks one, the largest that fits up to stop 4, else the largest that fits.
  defp side_stop(state, side) do
    stops = raw_stops(state)

    with %{"plug_on" => ^side, "stop" => n} <- auto(state),
         %{} = stop <- Enum.find(stops, &(&1["stop"] == n and feasible?(&1, side))) do
      stop
    else
      _ ->
        case Enum.filter(stops, &feasible?(&1, side)) do
          [] -> nil
          fit -> fit |> Enum.filter(&(&1["stop"] <= @auto_stop)) |> List.last() || List.last(fit)
        end
    end
  end

  # Auto's height for a stop: the preview's own where it chose that stop and side, else
  # auto's height (5 mm at most) held to the room behind the stop, rounded down so Start
  # cut never asks for more than the room.
  defp auto_height(state, %{"stop" => n} = stop, side) do
    case auto(state) do
      %{"plug_on" => ^side, "stop" => ^n, "height" => h} when is_number(h) and h > 0 ->
        h

      auto ->
        wanted =
          if is_number(auto["height"]) and auto["height"] > 0,
            do: auto["height"],
            else: @auto_height

        wanted |> min(max_height(stop, side)) |> max(@min_height) |> floor_to(1)
    end
  end

  defp feasible?(stop, side), do: max_height(stop, side) >= @min_height - 1.0e-9

  defp max_height(stop, side) do
    case stop["max_height"] do
      %{^side => h} when is_number(h) -> h
      _ -> 0.0
    end
  end

  # ---- what the panel shows ----------------------------------------------------

  @doc """
  What Start cut makes, every auto filled in: `fill`, `plug_on` (the side),
  `stop`, `area` (% of the cut), `height`, `taper`, `tolerance` (the gap in
  mm) and `wall` (mm round the socket). Before a preview the stop is nil.
  """
  @spec effective(t()) :: map()
  def effective(state) do
    p = state.params
    auto = auto(state) || %{}
    side = if p["plug_on"] == "auto", do: auto["plug_on"] || "piece", else: p["plug_on"]

    stop =
      if is_number(p["area"]) and p["area"] > 0,
        do: nearest_stop(state, p["area"], side),
        else: side_stop(state, side)

    height =
      cond do
        is_number(p["height"]) and p["height"] > 0 -> p["height"]
        stop -> auto_height(state, stop, side)
        true -> @min_height
      end

    tolerance = tolerance(state)

    fill =
      if p["fill"] == "bulge" and not bulge?(state),
        do: "planar",
        else: p["fill"]

    %{
      fill: fill,
      plug_on: side,
      stop: stop && stop["stop"],
      area: stop && stop["area_pct"],
      height: height,
      taper: p["taper"],
      tolerance: tolerance,
      wall: stop && wall(stop, tolerance, p["taper"])
    }
  end

  @doc "Effective magnet and pentagonal peg dimensions for the Step 2 connector UI."
  @spec connector_values(t()) :: map()
  def connector_values(state) do
    p = state.params
    {preset_d, preset_t, _} = Map.get(@magnet_presets, p["magnet"], {6.0, 2.0, "6×2 mm"})

    %{
      magnet: p["magnet"],
      magnet_diameter:
        if(is_number(p["magnet_diameter"]) and p["magnet_diameter"] > 0,
          do: p["magnet_diameter"],
          else: preset_d
        ),
      magnet_depth:
        if(is_number(p["magnet_depth"]) and p["magnet_depth"] > 0,
          do: p["magnet_depth"],
          else: preset_t
        ),
      peg_size: if(is_number(p["peg_size"]) and p["peg_size"] > 0, do: p["peg_size"], else: 6.0)
    }
  end

  # An area the person set: the nearest stop with room on the side, as plug.py takes it
  # (its tie goes to the bigger stop).
  defp nearest_stop(state, pct, side) do
    case Enum.filter(raw_stops(state), &feasible?(&1, side)) do
      [] -> nil
      fit -> Enum.min_by(fit, &{abs(&1["area_pct"] - pct), -&1["stop"]})
    end
  end

  # The socket's wall at the cut: the footprint's inset less the gap across the draft.
  defp wall(%{"t" => t}, tolerance, taper) when is_number(t),
    do: round_to(t - tolerance / :math.cos(taper * :math.pi() / 180), 2)

  defp wall(_stop, _tolerance, _taper), do: nil

  @doc "The gap round the plug in mm: `tolerance` when set, else the fit's (a press fit seats at 0.10)."
  @spec tolerance(t()) :: number()
  def tolerance(%{params: %{"tolerance" => t}}) when is_number(t) and t > 0, do: t
  def tolerance(%{params: %{"fit" => fit}, fit: fits}), do: gap(fits, fit)

  defp gap(fits, name) do
    g = fits[name] || @default_fit[name]
    g = if is_number(g), do: g, else: @default_fit[name]
    round_to(if(name == "press", do: max(g, @xy_error), else: g), 2)
  end

  @doc """
  The Tolerance slider's detents: `{label, mm}` for Press, Slip and Free at
  the printer's fits.
  """
  @spec fits(t()) :: [{String.t(), number()}]
  def fits(state), do: Enum.map(@fits, &{String.capitalize(&1), gap(state.fit, &1)})

  @doc "Where the fits come from: \"Measured on X1C, PLA\" or \"Default fits\"."
  @spec fit_source(t(), String.t() | nil) :: String.t()
  def fit_source(%{fit: %{"source" => "measured"}, printer: printer}, material) do
    title = (printer || %{})["title"] || (printer || %{})["id"] || "your printer"
    title = String.replace(title, "Bambu Lab ", "")
    "Measured on #{title}, #{String.upcase(material || "pla")}"
  end

  def fit_source(_state, _material), do: "Default fits"

  @doc """
  The six area stops for the Area slider, with the side the plug is on:
  `%{stop, area_pct, ok, why, max_height}`. A stop is ok when that side has
  room for at least the shortest plug.
  """
  @spec stops(t()) :: [map()]
  def stops(state) do
    side = effective(state).plug_on

    Enum.map(raw_stops(state), fn s ->
      ok = feasible?(s, side)

      %{
        stop: s["stop"],
        area_pct: s["area_pct"],
        ok: ok,
        why: if(ok, do: nil, else: blank(s["why"]) || "Too shallow for a 2 mm plug"),
        max_height: max_height(s, side)
      }
    end)
  end

  @doc """
  Ranges the Area slider hatches: runs of stops that don't fit, each with
  its reason, as `ClayWeb.UI.Slider` takes them (edges allowed except at
  the slider's ends).
  """
  @spec blocked_stops(t()) :: [map()]
  def blocked_stops(state) do
    stops = stops(state)
    last = length(stops)

    stops
    |> Enum.chunk_by(&{&1.ok, &1.why})
    |> Enum.reject(fn [s | _] -> s.ok end)
    |> Enum.map(fn [first | _] = run ->
      a = first.stop
      b = List.last(run).stop

      %{
        from: if(a == 1, do: 1, else: a - 0.5),
        to: if(b == last, do: last, else: b + 0.5),
        reason: first.why
      }
    end)
  end

  @doc "The tallest plug the current stop has room for on its side, or nil."
  @spec max_plug(t()) :: number() | nil
  def max_plug(state) do
    e = effective(state)

    case Enum.find(stops(state), &(&1.stop == e.stop)) do
      %{max_height: h} when h > 0 -> h
      _ -> nil
    end
  end

  @doc """
  The one line under the controls: "Plug 2.9 mm on the piece · 18% of the
  cut · walls 2.7 mm · 0.20 mm gap", or what a planar cut does.
  """
  @spec summary(t()) :: String.t()
  def summary(state) do
    e = effective(state)
    cuts = length(seams(state))

    case e do
      %{fill: "planar"} ->
        "Glued flat" <> if(cuts > 1, do: " across #{cuts} cuts", else: "")

      %{fill: "magnet"} ->
        cv = connector_values(state)

        "Magnet pockets · #{dim(cv.magnet_diameter)}×#{dim(cv.magnet_depth)} mm · #{mm(e.tolerance, 2)} mm gap"

      %{fill: "pentagon"} ->
        cv = connector_values(state)

        "Keyed pentagonal peg · #{mm(cv.peg_size, 1)} mm · #{mm(e.height, 1)} mm high on the #{side_word(e.plug_on)}"

      %{stop: nil} ->
        "Plug on the #{side_word(e.plug_on)}"

      _ ->
        [
          "Plug #{mm(e.height, 1)} mm on the #{side_word(e.plug_on)}",
          "#{pct(e.area)} of the cut",
          e.wall && "walls #{mm(e.wall, 1)} mm",
          "#{mm(e.tolerance, 2)} mm gap"
        ]
        |> Enum.filter(& &1)
        |> Enum.join(" · ")
    end
  end

  @doc ~s(The piece in words: "12 × 13 × 32 mm · 8% of Boy", from the mark or the preview.)
  @spec piece_words(t()) :: String.t() | nil
  def piece_words(state) do
    piece =
      case state do
        %{mark: %{piece: %{} = p}} ->
          p

        %{preview: %{result: %{"piece" => p}}} ->
          if not stale?(state), do: %{size: p["size"], share: p["share"]}

        _ ->
          nil
      end

    case piece do
      %{size: [_, _, _] = size} = p ->
        dims = Enum.map_join(size, " × ", &dim/1)
        share = if is_number(p[:share]), do: " · #{pct(p.share * 100)} of #{state.name}", else: ""
        dims <> " mm" <> share

      _ ->
        nil
    end
  end

  @doc """
  The preview's checks: `%{code, ok, text}`. A planar cut has no plug, so
  the plug's walls and seat aren't among them.
  """
  @spec checks(t()) :: [map()]
  def checks(%{preview: %{result: %{"ok" => true, "checks" => checks}}} = state)
      when is_list(checks) do
    plug? = effective(state).fill == "bulge"

    for c <- checks,
        plug? or c["code"] not in ~w(walls seat),
        do: %{code: c["code"], ok: c["ok"] == true, text: c["text"]}
  end

  def checks(_state), do: []

  @doc """
  Whether the step can go on: step 1 to Continue (a tap that takes the
  piece, or a closed curve), step 2 to Start cut (a fresh preview that
  found the cut, with no slider in a range it hatches). Never while busy.
  """
  @spec ready?(t()) :: boolean()
  def ready?(%{busy: busy}) when busy != nil, do: false

  def ready?(%{step: :mark, method: :tap} = state), do: takes(state) > 0

  def ready?(%{step: :mark, method: :draw} = state),
    do: match?(%{closed: true}, state.mark) and marking(state)["curve"] != []

  def ready?(%{step: :surface} = state),
    do:
      match?(%{result: %{"ok" => true}}, state.preview) and not stale?(state) and
        not hatched?(state)

  def ready?(_state), do: false

  # A plug taller than its room, or a gap it won't seat at: the plugin would shrink the
  # plug or refuse, so Start cut waits for the slider to leave the hatching.
  defp hatched?(state) do
    e = effective(state)
    room = max_plug(state)

    e.fill == "bulge" and
      (e.tolerance < @xy_error or (room != nil and e.height > room + 1.0e-9))
  end

  # ---- the agent and Start cut --------------------------------------------------

  @doc """
  The panel's state from curve_split params (what the agent asks
  `show_user` to propose), over `state`. Seeds and a curve that don't hold
  are left out; a curve marks by drawing.
  """
  @spec from_params(map() | nil, t()) :: t()
  def from_params(params, state) do
    params = for {k, v} <- params || %{}, into: %{}, do: {to_string(k), v}
    seeds = with {:ok, s} <- seeds(params["seeds"]), do: s, else: (_ -> [])
    curve = with {:ok, c} <- curve(params["curve"]), do: c, else: (_ -> [])

    simple =
      params
      |> Map.take(Map.keys(@params))
      |> Enum.filter(fn {k, v} -> valid?(k, v) end)
      |> Map.new()

    state = %{state | params: Map.merge(state.params, simple)}

    if seeds == [] and curve == [],
      do: state,
      else: %{
        state
        | seeds: seeds,
          curve: curve,
          method: if(curve == [], do: :tap, else: :draw),
          mark:
            if(curve == [], do: nil, else: %{closed: true, drawing: 0, attached: 0, piece: nil}),
          step: :mark,
          preview: nil,
          confirm: false,
          error: nil,
          restore: true
      }
  end

  defp valid?(key, v) do
    case @schema[key] do
      %{"enum" => enum} -> v in enum
      %{"minimum" => min, "maximum" => max} -> is_number(v) and v >= min and v <= max
    end
  end

  @doc """
  The `plugin_run` arguments Start cut makes: the marking and the params,
  with the fill the preview allows.
  """
  @spec to_args(t()) :: map()
  def to_args(state) do
    e = effective(state)

    # What the panel shows is what is cut: auto's area and height as the preview chose them.
    sized =
      if e.fill == "bulge" and e.stop,
        do: %{"area" => e.area, "height" => e.height, "plug_on" => e.plug_on},
        else: %{}

    base_params =
      case e.fill do
        "magnet" ->
          Map.drop(state.params, ~w(peg_size))

        "pentagon" ->
          Map.drop(state.params, ~w(magnet magnet_diameter magnet_depth))

        _ ->
          Map.drop(state.params, ~w(magnet magnet_diameter magnet_depth peg_size))
      end

    params =
      state
      |> marking()
      |> Map.merge(base_params)
      |> Map.merge(sized)
      |> Map.put("fill", e.fill)

    %{"plugin" => @plugin, "inputs" => %{"object" => state.object}, "params" => params}
  end

  # ---- helpers ----------------------------------------------------------------

  @doc "The side's word: piece or the rest of the part."
  def side_word("rest"), do: "rest"
  def side_word(_), do: "piece"

  defp blank(s) when is_binary(s) and s != "", do: s
  defp blank(_), do: nil

  defp mm(n, digits) when is_number(n),
    do: :erlang.float_to_binary(n * 1.0, decimals: digits)

  # As the viewer's chip has it: a tenth under 10 mm.
  defp dim(n) when is_number(n) and n < 10, do: mm(n, 1)
  defp dim(n) when is_number(n), do: Integer.to_string(round(n))

  defp pct(n) when is_number(n) and n > 0 and n < 1, do: "Under 1%"
  defp pct(n) when is_number(n), do: "#{round(n)}%"

  defp round_to(n, digits), do: whole(Float.round(n * 1.0, digits))

  # The nudge keeps a value that is already on the step (2.3, stored a hair under) on it.
  defp floor_to(n, digits), do: whole(Float.floor(n + 1.0e-9, digits))

  defp whole(r), do: if(r == trunc(r), do: trunc(r), else: r)

  defp num(n) when is_number(n), do: {:ok, n}

  defp num(raw) when is_binary(raw) do
    case Float.parse(raw) do
      {f, _} -> {:ok, f}
      :error -> :error
    end
  end

  defp num(_), do: :error
end
