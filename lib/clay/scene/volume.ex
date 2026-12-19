defmodule Clay.Scene.Volume do
  @moduledoc """
  Volumes: primitives pinned to a printed part that change it (docs/SCENES.md,
  "Volumes"). An object with role `volume` carries a `volume` map that says
  what it does:

    * `carve` — cuts it out, optionally growing by `fit` (`press`, `slip`, or
      `free`; without one it cuts its exact size)
    * `add` — joins it to the part while keeping `clay_negative` pockets and
      `clay_holes()` open
    * `settings` — marks a Bambu Studio modifier region with per-zone `settings`
      (`wall_loops`, `sparse_infill_density`, `sparse_infill_pattern`,
      `top_shell_layers`, `bottom_shell_layers`)
    * `supports` — marks a Bambu Studio support enforcer region
    * `no_supports` — marks a Bambu Studio support blocker region

  Geometry kinds (`carve`, `add`) bake into the part's STL via
  `Clay.Assembly.Compose`. Zone kinds (`settings`, `supports`, `no_supports`)
  change no geometry or part render key; they export as Bambu 3MF modifier and
  support volumes attached to the part and run a cached coverage check.

  Every rule about volumes lives here: `Clay.Scene.validate/1` reports
  `errors/1`, and `Clay.Scene.update_object/3` merges a `volume` map with
  `merge/2`.
  """

  alias Clay.{Project, Scene, Settings}
  alias Clay.Scene.Object

  @kinds ~w(carve add settings supports no_supports)
  # The kinds that change geometry, so they can change a plugin's source too.
  @geometry ~w(carve add)
  # The kinds that steer slicing in Bambu Studio without changing the part's STL.
  @zones ~w(settings supports no_supports)
  # The keys each kind takes besides `kind`.
  @takes %{
    "carve" => ~w(fit),
    "add" => [],
    "settings" => ~w(settings),
    "supports" => [],
    "no_supports" => []
  }
  # Must match plugins/print_extras/main.py PATTERNS and per-region SETTINGS ranges.
  @infill_patterns ~w(crosshatch grid gyroid cubic adaptivecubic honeycomb 3dhoneycomb triangles zig-zag lightning)
  @settings_keys %{
    "wall_loops" => {:int, 1, 20},
    "sparse_infill_density" => {:percent, 0, 100},
    "sparse_infill_pattern" => {:enum, @infill_patterns},
    "top_shell_layers" => {:int, 0, 30},
    "bottom_shell_layers" => {:int, 0, 30}
  }
  @object_only_settings ~w(layer_height seam_position seam_slope_type brim_type brim_width ironing_type enable_support support_type)
  # Presets recognized by equality (no preset name is stored in scene.json).
  # `stronger` matches print_extras' `strong` so "stronger" means one thing everywhere.
  @presets %{
    "stronger" => %{
      "wall_loops" => 6,
      "top_shell_layers" => 6,
      "bottom_shell_layers" => 5,
      "sparse_infill_density" => 30,
      "sparse_infill_pattern" => "gyroid"
    },
    "solid" => %{
      "sparse_infill_density" => 100
    },
    "lighter" => %{
      "wall_loops" => 2,
      "sparse_infill_density" => 10
    }
  }
  # The protected cut that stands for a part's own clay_holes() (Compose).
  @holes_cut "clay_holes()"
  @fits ~w(press slip free)
  @fixed ~w(at motion clearance holes tolerance print laser derived)a
  {fixed, [last]} = Enum.split(@fixed, -1)
  @fixed_error "a volume moves with its part and takes no #{Enum.join(fixed, ", ")} or #{last}"
  @roles %{
    "fixture" => "a fixture",
    "reference" => "a reference",
    "source" => "a plugin's source",
    "volume" => "a volume"
  }

  @doc "The kinds this build can apply."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "Whether a volume, volume map, or kind string changes the part's STL geometry."
  @spec geometry?(Object.t() | map() | String.t() | nil) :: boolean()
  def geometry?(%Object{role: "volume", volume: v}), do: geometry?(v)
  def geometry?(%{"kind" => kind}), do: kind in @geometry
  def geometry?(kind) when is_binary(kind), do: kind in @geometry
  def geometry?(_), do: false

  @doc "Whether a volume, volume map, or kind string is a Bambu print/support zone."
  @spec zone?(Object.t() | map() | String.t() | nil) :: boolean()
  def zone?(%Object{role: "volume", volume: v}), do: zone?(v)
  def zone?(%{"kind" => kind}), do: kind in @zones
  def zone?(kind) when is_binary(kind), do: kind in @zones
  def zone?(_), do: false

  @doc "The allowlisted per-region modifier setting keys and their validation rules."
  @spec settings_keys() :: %{String.t() => tuple()}
  def settings_keys, do: @settings_keys

  @doc "The infill patterns Bambu Studio accepts in modifier zones."
  @spec infill_patterns() :: [String.t()]
  def infill_patterns, do: @infill_patterns

  @doc "Named presets for `settings` volumes, recognized by map equality."
  @spec presets() :: %{String.t() => map()}
  def presets, do: @presets

  @doc """
  Returns the preset name (`"stronger"`, `"solid"`, `"lighter"`) matching
  `settings` by equality, or `"custom"` when it doesn't match a built-in preset.
  """
  @spec preset(map() | nil) :: String.t()
  def preset(settings) when is_map(settings) do
    clean = Map.reject(settings, fn {_k, v} -> is_nil(v) end)

    Enum.find_value(@presets, "custom", fn {name, map} ->
      if same_settings?(clean, map), do: name
    end)
  end

  def preset(_), do: "custom"

  defp same_settings?(a, b) when map_size(a) != map_size(b), do: false

  defp same_settings?(a, b) do
    Enum.all?(b, fn {k, v} ->
      case Map.fetch(a, k) do
        {:ok, av} when is_number(av) and is_number(v) -> av == v
        {:ok, av} -> av == v
        :error -> false
      end
    end)
  end

  @doc """
  Returns the full settings patch for a preset, with `nil` for allowlisted keys
  that the preset leaves out, so switching presets drops earlier keys via `merge/2`.
  """
  @spec preset_settings(String.t()) :: map() | nil
  def preset_settings(name) when is_map_key(@presets, name) do
    base = Map.new(Map.keys(@settings_keys), &{&1, nil})
    Map.merge(base, @presets[name])
  end

  def preset_settings(_), do: nil

  @doc """
  Formats a validated `settings` map as Bambu Studio `model_settings.config`
  metadata strings (e.g. `30` -> `"30%"`, `6` -> `"6"`).
  """
  @spec format_settings(map()) :: %{String.t() => String.t()}
  def format_settings(settings) when is_map(settings) do
    for {k, v} <- settings,
        rule = @settings_keys[k],
        not is_nil(v),
        into: %{} do
      {k, format_setting(rule, v)}
    end
  end

  defp format_setting({:int, _, _}, v), do: Integer.to_string(trunc(v))

  defp format_setting({:percent, _, _}, v) when is_float(v) and v == trunc(v),
    do: "#{trunc(v)}%"

  defp format_setting({:percent, _, _}, v) when is_float(v),
    do: "#{:erlang.float_to_binary(v, [:compact, decimals: 2])}%"

  defp format_setting({:percent, _, _}, v), do: "#{v}%"
  defp format_setting({:enum, _}, v), do: to_string(v)

  @doc "The fits a carve can grow by; without one it cuts its exact size."
  @spec fits() :: [String.t()]
  def fits, do: @fits

  @doc """
  The id an add's `trimmed_by` gives a part's own `clay_holes()`, which can't
  be an object's: every other protected cut is a fixture's pocket, by its id.
  """
  @spec holes_cut() :: String.t()
  def holes_cut, do: @holes_cut

  @doc "The volumes pinned to `id`, in scene order."
  @spec on(Scene.t(), String.t()) :: [Object.t()]
  def on(%Scene{} = scene, id),
    do: scene |> Scene.children(id) |> Enum.filter(&(&1.role == "volume"))

  @doc """
  The volumes on the sources `id` was made from (`Clay.Scene.sources_of/2`),
  nearest source first. They are cut into what each plugin was given, so
  `id`'s STL holds them too.
  """
  @spec on_sources(Scene.t(), String.t()) :: [Object.t()]
  def on_sources(%Scene{} = scene, id),
    do: Enum.flat_map(Scene.sources_of(scene, id), &on(scene, &1.id))

  @doc """
  The id of the part `volume` changes: what its parent ends up as
  (`Clay.Scene.owner/2`). Its `parent` when that isn't in the scene.
  """
  @spec of(Scene.t(), Object.t()) :: String.t() | nil
  def of(%Scene{} = scene, %Object{parent: parent}) do
    case parent && Scene.get(scene, parent) do
      %Object{} = p -> Scene.owner(scene, p).id
      _ -> parent
    end
  end

  @doc """
  What Clay calls baking volumes of `kinds` into a part, for its copy: the
  verb and its -ing form. Carves alone (or none) are `{"carve", "carving"}`,
  adds alone `{"add to", "adding to"}` and both `{"change", "changing"}`.
  """
  @spec verb([String.t()]) :: {String.t(), String.t()}
  def verb(kinds) do
    case {"carve" in kinds, "add" in kinds} do
      {true, true} -> {"change", "changing"}
      {false, true} -> {"add to", "adding to"}
      _carves -> {"carve", "carving"}
    end
  end

  @doc """
  Every broken volume rule in `scene`, each prefixed with the id of the object
  it is about. `[]` when they all hold.
  """
  @spec errors(Scene.t()) :: [String.t()]
  def errors(%Scene{objects: objects} = scene) do
    by_id = Map.new(objects, &{&1.id, &1})

    for o <- objects,
        error <- o |> object_errors(scene, by_id) |> List.flatten(),
        error != nil,
        do: "#{label(o)}: #{error}"
  end

  defp label(%Object{id: id}) when is_binary(id), do: id
  defp label(%Object{id: id}), do: inspect(id)

  defp object_errors(%Object{role: "volume"} = v, scene, by_id) do
    [
      volume_errors(v.volume),
      parent_errors(v, by_id[v.parent], scene),
      unless(match?(%{"type" => "primitive"}, v.source),
        do: "a volume is a primitive box, cylinder or sphere"
      ),
      if(Enum.any?(@fixed, &(Map.fetch!(v, &1) != nil)), do: @fixed_error),
      unless(v.visible == true,
        do: "a volume always acts on its part, so it can't be hidden: delete it instead"
      ),
      unless(is_binary(v.color) and String.downcase(v.color) == Object.default_color("volume"),
        do: "a volume's colour comes from what it does"
      ),
      if(Scene.glob?(v.anchor),
        do: "a volume can't use a glob anchor (#{v.anchor}) yet: pin one volume to one anchor"
      ),
      pinned_error(v, by_id, scene)
    ]
  end

  defp object_errors(%Object{} = o, scene, by_id) do
    [
      unless(is_nil(o.volume), do: "only volumes (role volume) take volume"),
      laser_error(o, scene),
      pinned_error(o, by_id, scene)
    ]
  end

  defp volume_errors(%{"kind" => kind} = volume) when kind in @kinds do
    takes = ["kind" | @takes[kind]]

    [
      case Map.keys(volume) -- ["fit", "settings" | takes] do
        [] -> nil
        extra -> "volume doesn't take #{Enum.join(extra, ", ")} (#{Enum.join(takes, ", ")})"
      end,
      cond do
        volume["fit"] == nil -> nil
        "fit" not in takes -> "only a carve takes fit"
        volume["fit"] not in @fits -> "volume.fit must be press, slip or free"
        true -> nil
      end,
      settings_errors(kind, volume["settings"])
    ]
  end

  defp volume_errors(%{"kind" => _}), do: "volume.kind must be one of #{Enum.join(@kinds, ", ")}"
  defp volume_errors(_), do: ~s(a volume needs volume: {"kind": "carve"} or another kind)

  defp settings_errors("settings", settings) when is_map(settings) and map_size(settings) > 0 do
    allowed = @settings_keys |> Map.keys() |> Enum.sort() |> Enum.join(", ")

    for {k, v} <- Enum.sort(settings) do
      cond do
        k in @object_only_settings ->
          "volume.settings doesn't take #{k}: that setting is for the whole part"

        not Map.has_key?(@settings_keys, k) ->
          "volume.settings doesn't take #{k} (it takes #{allowed})"

        true ->
          setting_value_error(k, @settings_keys[k], v)
      end
    end
  end

  defp settings_errors("settings", _missing) do
    allowed = @settings_keys |> Map.keys() |> Enum.sort() |> Enum.join(", ")
    "volume.settings needs at least one of #{allowed}"
  end

  defp settings_errors(_kind, nil), do: nil
  defp settings_errors(_kind, _settings), do: "only a settings volume takes settings"

  defp setting_value_error(k, {:int, lo, hi}, v) do
    unless is_integer(v) and v >= lo and v <= hi,
      do: "volume.settings.#{k} must be a whole number from #{lo} to #{hi}"
  end

  defp setting_value_error(k, {:percent, lo, hi}, v) do
    unless is_number(v) and v >= lo and v <= hi,
      do: "volume.settings.#{k} must be a number from #{lo} to #{hi}"
  end

  defp setting_value_error(k, {:enum, vals}, v) do
    unless is_binary(v) and v in vals,
      do: "volume.settings.#{k} must be one of #{Enum.join(vals, ", ")}"
  end

  defp parent_errors(%Object{parent: nil}, _parent, _scene),
    do: "a volume needs a parent: the part it changes"

  # Scene.validate/1 reports a parent that isn't in the scene.
  defp parent_errors(_v, nil, _scene), do: nil

  # A plugin's source bakes its volumes for the part made from it, so a carve or an add may
  # sit there too.
  defp parent_errors(v, %Object{} = parent, scene) do
    part = Scene.owner(scene, parent)

    cond do
      part.role != "part" or (parent.role == "source" and not geometry?(v.volume)) ->
        "a volume's parent must be a printed part (#{parent.id} is #{Map.get(@roles, parent.role, parent.role)})"

      Clay.Laser.part?(part) ->
        "#{part.id} is laser cut, so volumes can't change it: change its 2D drawing"

      true ->
        nil
    end
  end

  # Laser export cuts the 2D drawing, so a carve would show and never cut.
  defp laser_error(%Object{} = o, scene) do
    case Clay.Laser.part?(o) && on(scene, o.id) do
      [_ | _] = volumes ->
        "has volumes (#{Enum.map_join(volumes, ", ", & &1.id)}), so it can't be laser cut: remove them first"

      _ ->
        nil
    end
  end

  defp pinned_error(%Object{parent: parent}, by_id, scene) do
    case by_id[parent] do
      %Object{role: "volume"} = v ->
        "nothing can be pinned to a volume: pin it to #{of(scene, v)}"

      _ ->
        nil
    end
  end

  @doc """
  Merges a change into a `volume` map, for `Clay.Scene.update_object/3`. With
  the same kind, or none given, keys merge one by one (and `settings` merges
  key by key, dropping `nil` entries). A new kind starts over from the keys of
  `new` that it takes, so a carve made into an add loses its `fit`, and leaving
  `settings` loses `settings`. A key set to `nil` goes.
  """
  @spec merge(map() | nil, map()) :: map()
  def merge(old, %{} = new) do
    old = old || %{}
    kind = Map.get(new, "kind", old["kind"])

    merged =
      if kind == old["kind"] do
        Map.merge(old, new, fn
          "settings", %{} = a, %{} = b ->
            Map.merge(a, b) |> Map.reject(fn {_k, v} -> is_nil(v) end)

          _k, _a, b ->
            b
        end)
      else
        new
        |> Map.take(["kind" | Map.get(@takes, kind, [])])
        |> Map.update("settings", nil, fn
          %{} = s -> Map.reject(s, fn {_k, v} -> is_nil(v) end)
          other -> other
        end)
      end

    Map.reject(merged, fn {_k, v} -> is_nil(v) end)
  end

  @doc """
  How much a fit carve grows, from the measured fit of the material its part
  prints in: `g` on every face, and `hole`, the diameter allowance a round
  carve also takes, as every catalog hole does. `source` is `:measured` when
  that fit was read off a print (it is in the saved fit's `tried`). Nil for
  anything that isn't a fit carve.
  """
  @spec gap(Project.t(), Scene.t(), Object.t()) ::
          %{g: float(), hole: float(), source: :measured | :default} | nil
  def gap(project, %Scene{} = scene, %Object{role: "volume", volume: %{"fit" => fit}} = v)
      when fit in @fits do
    part = Scene.get(scene, of(scene, v))
    fits = Settings.fit(project, nil, ((part && part.print) || %{})["material"])
    measured? = fits["source"] == "measured" and fit in List.wrap(fits["tried"])

    %{
      g: fits[fit] * 1.0,
      hole: fits["hole"] * 1.0,
      source: if(measured?, do: :measured, else: :default)
    }
  end

  def gap(_project, _scene, _o), do: nil

  @doc """
  What the last bake of each part did, in words, under today's names. `raw`
  maps a part's id to its final sidecar's raw `volumes` effects, `pieces` and
  `repaired` (`Clay.Assembly.Compose`). The result maps the id of each part
  and volume something is said about to what is said, in order; a volume
  that has left the scene has nothing.
  """
  @spec notes(Scene.t(), map()) :: %{String.t() => [String.t()]}
  def notes(%Scene{} = scene, raw) do
    for {id, facts} <- Enum.sort(raw),
        %Object{} = target <- [Scene.get(scene, id)],
        part = Scene.owner(scene, target),
        {about, note} <- part_notes(part, facts) ++ volume_notes(scene, part, facts["volumes"]),
        reduce: %{} do
      acc -> Map.update(acc, about, [note], &(&1 ++ [note]))
    end
  end

  # A volume that takes or adds less than this, in mm³ and as a share of
  # itself, does nothing; a 1 x 1 mm pin hole (0.8 mm³) carves something.
  @nothing_mm3 1
  @nothing_share 0.02
  @wide_mm 5

  defp part_notes(part, facts) do
    the = the(part)
    repaired = facts["repaired"] || %{}
    {_verb, doing} = verb(baked_kinds(facts["volumes"]))

    [
      case repaired do
        %{"loops" => n, "widest_mm" => w} when n > 0 and w >= @wide_mm ->
          "Clay closed a #{round(w)} mm opening in #{the}'s surface before #{doing} it: check it looks right."

        %{"loops" => 1} ->
          "Clay closed a small gap in #{the}'s surface before #{doing} it."

        %{"loops" => n} when n > 1 ->
          "Clay closed #{n} small gaps in #{the}'s surface before #{doing} it."

        _ ->
          nil
      end,
      if(repaired["flipped"] == true,
        do: "Clay turned #{the}'s surface right side out before #{doing} it."
      ),
      case facts["pieces"] do
        %{"U" => u, "F" => f} when is_integer(u) and f > u ->
          "Carving cuts #{the} into #{f} pieces."

        _ ->
          nil
      end
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&{part.id, &1})
  end

  # The kinds a bake applied, from its effects: an add's measures what it added.
  defp baked_kinds(effects) do
    for {_id, effect} <- effects || %{},
        kind <-
          (cond do
             Map.has_key?(effect, "added_mm3") -> ["add"]
             Map.has_key?(effect, "removed_mm3") -> ["carve"]
             true -> []
           end),
        do: kind
  end

  defp volume_notes(scene, part, effects) do
    for {id, effect} <- Enum.sort(effects || %{}),
        %Object{role: "volume"} = v <- [Scene.get(scene, id)],
        note <- effect_notes(scene, part, own_mm3(v.source), effect),
        do: {id, note}
  end

  defp effect_notes(_scene, part, own, %{"covers_mm3" => covers}) do
    if nothing?(covers, own),
      do: ["Doesn't reach #{the(part)}: it changes nothing."],
      else: []
  end

  defp effect_notes(_scene, part, own, %{"removed_mm3" => removed} = effect) do
    the = the(part)

    if nothing?(removed, own) do
      ["Carves nothing: #{the} has no material there."]
    else
      [
        effect["already"] == true &&
          "Already a hole in #{the}: this only makes it bigger by its fit.",
        effect["sealed"] == true &&
          "Sealed inside #{the}: it prints as a hidden hollow. To seal a magnet in, use a catalog magnet's captive pocket."
      ]
      |> Enum.filter(&is_binary/1)
    end
  end

  # An add that only reaches cuts the part's code made adds nothing because of
  # them, so it says that rather than "already fills it".
  defp effect_notes(scene, part, own, %{"added_mm3" => added} = effect) do
    the = the(part)
    stops = cuts(scene, part, effect["trimmed_by"])

    cond do
      nothing?(added, own) and stops != nil ->
        ["Adds nothing: it stops at #{stops}."]

      nothing?(added, own) ->
        ["Adds nothing: #{the} already fills it."]

      true ->
        [
          effect["floats"] == true && "Floats free of #{the}: it would print as a loose piece.",
          stops && "Stops at #{stops}."
        ]
        |> Enum.filter(&is_binary/1)
    end
  end

  # "the Tape's pocket and the Stand's screw holes": the protected cuts an add
  # stops at, under today's names. Nil for none.
  defp cuts(_scene, _part, ids) when ids in [nil, []], do: nil

  defp cuts(scene, part, ids) do
    ids
    |> Enum.map(fn
      @holes_cut -> "#{the(part)}'s screw holes"
      id -> "#{the(Scene.get(scene, id) || %Object{id: id})}'s pocket"
    end)
    |> and_list()
  end

  defp and_list([one]), do: one
  defp and_list(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  # How much a volume takes or adds, which follows what else changed.
  @amounts ~w(removed_mm3 added_mm3)

  @doc """
  What changed in each volume since its part's last bake, one line per
  volume, under today's names. `changed` is the list a render returns for a
  part (`Clay.Assembly.Compose.apply/4`): `%{"id", "field", "was", "now"}`
  for each effect that moved. After two settle rounds a field can be listed
  twice; it reads as one change from its first `was` to its last `now`. A
  volume that has left the scene says nothing.
  """
  @spec changes(Scene.t(), [map()]) :: [String.t()]
  def changes(%Scene{} = scene, changed) do
    # A settle round's changes follow the round before's, so group by volume.
    for {id, fields} <- changed |> Enum.group_by(& &1["id"]) |> Enum.sort(),
        %Object{role: "volume"} = v <- [Scene.get(scene, id)],
        %Object{} = part <- [Scene.get(scene, of(scene, v))],
        # Being sealed, already made or loose is the news; how much it takes or adds follows.
        fields = fields |> settled() |> Enum.sort_by(&(&1["field"] in @amounts)),
        phrases = Enum.flat_map(fields, &change(scene, part, own_mm3(v.source), &1)),
        phrases != [],
        do: "#{id} " <> Enum.join(phrases, ", and ")
  end

  # A field that moved in both rounds goes from where it was before the first
  # to where the last left it, and says nothing when those match.
  defp settled(fields) do
    for {_field, [first | _] = rounds} <- Enum.group_by(fields, & &1["field"]),
        last = List.last(rounds),
        not same?(first["was"], last["now"]),
        do: %{first | "now" => last["now"]}
  end

  # Compose's tolerance (`Clay.Assembly.Compose`), within which nothing moved.
  defp same?(a, b) when is_number(a) and is_number(b), do: abs(a - b) <= 0.01 + 0.001 * abs(b)
  defp same?(a, b), do: a == b

  defp change(_scene, part, _own, %{"field" => "sealed", "now" => true}),
    do: ["is now sealed inside #{the(part)} (was open): it prints as a hidden hollow"]

  defp change(_scene, part, _own, %{"field" => "sealed", "now" => false}),
    do: ["now reaches #{the(part)}'s surface (was sealed inside)"]

  defp change(_scene, part, _own, %{"field" => "already", "now" => true}),
    do: ["is now over a hole #{the(part)} already has: it only makes it bigger by its fit"]

  defp change(_scene, part, _own, %{"field" => "already", "was" => true}),
    do: ["is no longer over a hole #{the(part)} already has"]

  defp change(_scene, part, _own, %{"field" => "floats", "now" => true}),
    do: ["now floats free of #{the(part)} (was joined): it would print as a loose piece"]

  defp change(_scene, part, _own, %{"field" => "floats", "was" => true}),
    do: ["now joins #{the(part)} (was floating free)"]

  defp change(scene, part, _own, %{"field" => "trimmed_by", "was" => was, "now" => now})
       when is_list(was) and is_list(now) do
    case cuts(scene, part, now) do
      nil -> ["no longer stops at #{cuts(scene, part, was)}"]
      stops -> ["now stops at #{stops}"]
    end
  end

  defp change(_scene, _part, own, %{"field" => "removed_mm3", "was" => was, "now" => now})
       when is_number(was) and is_number(now) do
    if nothing?(now, own),
      do: ["now carves nothing (was #{mm3(was)})"],
      else: ["now removes #{mm3(now)} (was #{mm3(was)})"]
  end

  defp change(_scene, _part, own, %{"field" => "added_mm3", "was" => was, "now" => now})
       when is_number(was) and is_number(now) do
    if nothing?(now, own),
      do: ["now adds nothing (was #{mm3(was)})"],
      else: ["now adds #{mm3(now)} (was #{mm3(was)})"]
  end

  defp change(_scene, part, own, %{"field" => "covers_mm3", "was" => was, "now" => now})
       when is_number(was) and is_number(now) do
    if nothing?(now, own),
      do: ["no longer reaches #{the(part)} (was #{mm3(was)})"],
      else: ["now covers #{mm3(now)} of #{the(part)} (was #{mm3(was)})"]
  end

  defp change(_scene, _part, _own, _change), do: []

  defp nothing?(mm3, own), do: mm3 < @nothing_mm3 and mm3 < @nothing_share * own

  defp mm3(n), do: "#{:erlang.float_to_binary(n * 1.0, [:compact, decimals: 1])} mm³"

  @doc "The nominal volume of a primitive source in mm³, without fit growth."
  @spec own_mm3(map()) :: float()
  def own_mm3(%{"shape" => "box", "size" => [x, y, z]}), do: x * y * z * 1.0
  def own_mm3(%{"shape" => "cylinder", "d" => d, "h" => h}), do: :math.pi() * d * d / 4 * h
  def own_mm3(%{"shape" => "sphere", "d" => d}), do: :math.pi() * d * d * d / 6
  def own_mm3(_), do: 0.0

  defp the(%Object{name: name, id: id}), do: "the #{name || id}"
end
