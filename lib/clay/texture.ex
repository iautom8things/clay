defmodule Clay.Texture do
  @moduledoc """
  The Texture panel's model: what the person picked, in plain terms, and the
  texture plugin's params it stands for (plugins/texture/manifest.json).

  The panel never has settings of its own. Every control is a texture param,
  so `to_args/3` is the `plugin_run` the agent would make, and a textured part
  opens the panel on the params its run was given (`from_params/2`).

  Where the texture goes is the plugin's region, in three parts the panel can
  show: the top and bottom angle masks (`exclude` `side` rules), a painted
  surface (a viewer selection, `include` to texture only it or `exclude` to
  keep it plain), and any other rules the agent wrote, which ride along
  untouched.
  """

  alias Clay.Plugins.Registry

  @categories ~w(grip geometric patterns organic fabric natural molded)

  # The manifest's defaults for what the panel shows. `scale: nil` is the
  # pattern's own tile size; `top`/`bottom` are the angle masks, 0 for none.
  @defaults %{
    pattern: "knurl",
    image: nil,
    scale: nil,
    depth: 0.6,
    direction: "out",
    rotation: 0,
    offset: [0, 0],
    invert: false,
    smoothing: 0,
    edge_fade: 1,
    projection: "auto",
    axis: "auto",
    resolution: 0,
    max_triangles: 1_000_000,
    outside_only: true,
    keep_clear: true,
    top: 30,
    bottom: 30,
    paint: "include",
    selection: nil,
    extra: %{"include" => [], "exclude" => []}
  }

  @photo_mm 30

  @type state :: map()

  @doc "The gallery's categories, in order."
  def categories, do: @categories

  @doc "The panel's starting state: the plugin's defaults."
  def defaults, do: @defaults

  @doc """
  The shipped textures from the plugin's `textures/index.json`, in gallery
  order: `%{id, title, category, tile_mm, aspect, depth, detail}`. Empty when the
  texture plugin isn't installed.
  """
  def catalog(dir \\ dir()) do
    with {:ok, body} <- File.read(Path.join(dir, "textures/index.json")),
         {:ok, index} <- Jason.decode(body) do
      index
      |> Enum.map(fn {id, t} ->
        %{
          id: id,
          title: t["title"] || id,
          category: t["category"] || "patterns",
          tile_mm: t["tile_mm"],
          aspect: t["aspect"] || 1.0,
          depth: t["depth"] || 0.6,
          detail: t["detail"] || 10,
          order: t["order"] || 999
        }
      end)
      |> Enum.sort_by(&{&1.order, &1.id})
    else
      _ -> []
    end
  end

  @doc "Whether the texture plugin is installed."
  def available?, do: Clay.Plugins.get("texture") != nil

  @doc "The plugin's folder."
  def dir, do: Path.join(Registry.dir(), "texture")

  @doc "The tile width the pattern uses when `scale` is unset: its own, or 30 mm for a photo."
  def natural_scale("image", _catalog), do: @photo_mm

  def natural_scale(pattern, catalog) do
    case Enum.find(catalog, &(&1.id == pattern)) do
      %{tile_mm: mm} when is_number(mm) -> mm
      _ -> 5
    end
  end

  @doc "The scale the panel shows: the set one, or the pattern's own."
  def scale(%{scale: s}, _catalog) when is_number(s) and s > 0, do: s
  def scale(%{pattern: p}, catalog), do: natural_scale(p, catalog)

  @doc """
  The panel's state from texture params (a run's given params, or what the
  agent asks `show_user` to preset), over `base`. Unknown keys are ignored;
  `image` is the project path of the photo input.
  """
  def from_params(params, base \\ @defaults, image \\ nil) do
    params = for {k, v} <- params || %{}, into: %{}, do: {to_string(k), v}

    simple =
      for {key, _} <- @defaults,
          key not in [:top, :bottom, :paint, :selection, :extra, :image],
          Map.has_key?(params, Atom.to_string(key)),
          into: %{},
          do: {key, value(key, params[Atom.to_string(key)])}

    state = base |> Map.merge(simple) |> Map.update!(:scale, &positive/1)
    state = if image, do: %{state | image: image}, else: state

    case params["region"] do
      %{} = region -> Map.merge(state, from_region(region))
      _ -> state
    end
  end

  defp value(:offset, [u, v]) when is_number(u) and is_number(v), do: [u, v]
  defp value(:offset, _), do: [0, 0]
  defp value(_key, v), do: v

  defp positive(s) when is_number(s) and s > 0, do: s
  defp positive(_), do: nil

  @doc """
  The angle masks, the painted surface and the leftover rules of a region.
  `{"include": [{"side": "sides"}]}` (sides only) reads as masks of
  90 - within_deg, which select the same faces.
  """
  def from_region(region) do
    include = List.wrap(region["include"])
    exclude = List.wrap(region["exclude"])

    acc = %{
      top: 0,
      bottom: 0,
      paint: "include",
      selection: nil,
      extra: %{"include" => [], "exclude" => []}
    }

    acc =
      Enum.reduce(include, acc, fn
        %{"selection" => id} = r, acc when map_size(r) == 1 and is_binary(id) ->
          %{acc | paint: "include", selection: id}

        %{"side" => "sides"} = r, acc when map_size(r) <= 2 ->
          mask = 90 - within(r)
          %{acc | top: max(acc.top, mask), bottom: max(acc.bottom, mask)}

        r, acc ->
          update_in(acc, [:extra, "include"], &(&1 ++ [r]))
      end)

    Enum.reduce(exclude, acc, fn
      %{"selection" => id} = r, acc when map_size(r) == 1 and is_binary(id) ->
        %{acc | paint: "exclude", selection: id}

      %{"side" => side} = r, acc when side in ["top", "bottom"] and map_size(r) <= 2 ->
        key = String.to_existing_atom(side)
        Map.put(acc, key, max(Map.fetch!(acc, key), within(r)))

      r, acc ->
        update_in(acc, [:extra, "exclude"], &(&1 ++ [r]))
    end)
  end

  defp within(rule) do
    case rule["within_deg"] do
      n when is_number(n) -> n
      _ -> 30
    end
  end

  @doc """
  The agent's own region rules that still apply: painting "only the painted
  area" replaces its include rules (its excludes stay).
  """
  def rules(%{selection: sel, paint: "include", extra: extra}) when is_binary(sel),
    do: %{extra | "include" => []}

  def rules(state), do: state.extra

  @doc "The plugin's region for the panel's state."
  def region(state) do
    side = fn name, deg ->
      if deg == 30, do: %{"side" => name}, else: %{"side" => name, "within_deg" => deg}
    end

    masks =
      [{"top", state.top}, {"bottom", state.bottom}]
      |> Enum.filter(fn {_, deg} -> is_number(deg) and deg > 0 end)
      |> Enum.map(fn {name, deg} -> side.(name, deg) end)

    painted = if state.selection, do: [%{"selection" => state.selection}], else: []
    {inc, exc} = if state.paint == "exclude", do: {[], painted}, else: {painted, []}

    rules = rules(state)

    %{
      "include" => rules["include"] ++ inc,
      "exclude" => rules["exclude"] ++ exc ++ masks
    }
    |> Map.reject(fn {_k, rules} -> rules == [] end)
  end

  @doc """
  Every texture param for the state, as `plugin_run` takes them. A rerun
  merges these over the old run's, so all of them go, defaults too. With the
  catalog, the scale is in mm even when it is the pattern's own, so the chat
  card says how big it is.
  """
  def params(state, catalog \\ []) do
    state
    |> Map.take(
      ~w(pattern depth direction rotation offset invert smoothing edge_fade projection axis
                  resolution max_triangles outside_only keep_clear)a
    )
    |> Map.put(:scale, if(catalog == [], do: state.scale || 0, else: scale(state, catalog)))
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    |> Map.put("region", region(state))
  end

  @doc """
  The `plugin_run` arguments that apply the state to object `id`: a rerun when
  the texture plugin made it (its run is redone on the untextured source, so
  nothing stacks, and a new photo replaces its old one), else a fresh run.
  """
  def to_args(state, id, rerun?, catalog \\ []) do
    image = if state.pattern == "image" and state.image, do: %{"image" => state.image}, else: %{}

    if rerun?,
      do:
        %{"rerun" => id, "inputs" => image, "params" => params(state, catalog)}
        |> Map.reject(&(elem(&1, 1) == %{})),
      else: %{
        "plugin" => "texture",
        "inputs" => Map.put(image, "object", id),
        "params" => params(state, catalog)
      }
  end

  @doc """
  Casts one field of the panel's form onto the state. Unknown fields and
  values that don't parse leave it as it was.
  """
  def put(state, field, raw)

  def put(state, field, raw)
      when field in ~w(depth rotation smoothing edge_fade resolution top bottom) do
    case num(raw) do
      {:ok, n} -> Map.put(state, String.to_existing_atom(field), n)
      :error -> state
    end
  end

  def put(state, "scale", raw) do
    case num(raw) do
      {:ok, n} when n > 0 -> %{state | scale: n}
      _ -> state
    end
  end

  def put(state, "max_triangles", raw) do
    case num(raw) do
      {:ok, n} -> %{state | max_triangles: n |> round() |> max(10_000) |> min(1_500_000)}
      :error -> state
    end
  end

  def put(state, field, raw) when field in ~w(offset_u offset_v) do
    case num(raw) do
      {:ok, n} ->
        [u, v] = state.offset
        %{state | offset: if(field == "offset_u", do: [n, v], else: [u, n])}

      :error ->
        state
    end
  end

  def put(state, field, raw) when field in ~w(invert outside_only keep_clear),
    do: Map.put(state, String.to_existing_atom(field), raw in [true, "true", "on"])

  def put(state, "skip_ends", raw) do
    if raw in [true, "true", "on"],
      do: %{state | top: nz(state.top), bottom: nz(state.bottom)},
      else: %{state | top: 0, bottom: 0}
  end

  def put(state, "direction", d) when d in ~w(out in both), do: %{state | direction: d}
  def put(state, "paint", p) when p in ~w(include exclude), do: %{state | paint: p}

  def put(state, "projection", p) when p in ~w(auto triplanar box cylinder wrap sphere planar),
    do: %{state | projection: p}

  def put(state, "axis", a) when a in ~w(auto x y z), do: %{state | axis: a}
  def put(state, _field, _raw), do: state

  defp nz(deg) when is_number(deg) and deg > 0, do: deg
  defp nz(_), do: 30

  @doc "A new pattern: the size goes back to the pattern's own; the rest stays."
  def pick(state, pattern), do: %{state | pattern: pattern, scale: nil}

  defp num(n) when is_number(n), do: {:ok, n}

  defp num(raw) when is_binary(raw) do
    case Float.parse(raw) do
      {f, _} -> {:ok, if(f == trunc(f), do: trunc(f), else: f)}
      :error -> :error
    end
  end

  defp num(_), do: :error
end
